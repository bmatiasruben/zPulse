#  -------------------------------------------------------------------------------------------------
#  Copyright (C) 2025 Matías Rubén Bolaños Wagner
#  SPDX-License-Identifier: GPL-3.0-or-later
#  ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- ---- --
from pynq import Overlay, MMIO, GPIO
from pathlib import Path
import numpy as np
import math
import os
import re
import time

BOARDS = ("zcu102", "pz_zu7ev")  #: Supported boards, bitstreams are named zPulse_<board>_<rate>.bit

CHANNELS: int = 8  #: Number of channels
MEMORY_WIDTH: int = 64

PHASE_REF_CHANNEL: int = 0  #: Channel 0 is the phase reference (aligned, offset fixed at 0)
PHASE_STEPS_PER_UI: int = 64  #: TX phase interpolator codes per UI (GTH)
PHASE_MAX_CODES: int = 4 * PHASE_STEPS_PER_UI - 1  #: Fine phase range (4 UI), so sweeps can cross a UI boundary
PHASE_APPLY = 1 << 16
PHASE_REALIGN = 1 << 17
PHASE_RESET = 1 << 31

def detect_board():
    """Return the board zPulse runs on (one of BOARDS), or None if it can't be determined.
    ZPULSE_BOARD (set by the installer for the web server) has priority. Otherwise the same
    sources as the installer are used: the BOARD variable of Pynq, its profile script (BOARD
    is missing under systemd/sudo) and the device tree model."""
    forced = os.environ.get("ZPULSE_BOARD", "").strip().lower()
    if forced in BOARDS:
        return forced

    ids = [os.environ.get("BOARD", "")]
    for path in ("/etc/profile.d/boardname.sh", "/proc/device-tree/model"):
        try:
            ids.append(Path(path).read_text(errors="ignore").replace("\0", ""))
        except OSError:
            pass
    ids = " ".join(ids).lower()
    if "zcu102" in ids:
        return "zcu102"
    if "zu7ev" in ids:
        return "pz_zu7ev"
    return None

def _split_bitstream_name(name):
    """Split zPulse_<board>_<rate> into (board, rest of the name), or (None, None)."""
    # longest board first, so a board name that is a prefix of another can't match the wrong one
    for board in sorted(BOARDS, key=len, reverse=True):
        prefix = f"zPulse_{board}_"
        if name.startswith(prefix):
            return board, name[len(prefix):]
    return None, None

def line_rate_from_name(name):
    """Line rate in Gbps from a bitstream name (zPulse_pz_zu7ev_12_5 -> 12.5), or None.
    The number is read after the board, the board itself can contain digits (zcu102)."""
    _, rest = _split_bitstream_name(Path(name).stem)
    match = re.match(r"(\d+)(?:_(\d+))?(?:_|$)", rest or "")
    if not match:
        return None
    rate = float(f"{match[1]}.{match[2] or 0}")
    return rate if rate > 0 else None

def resolution_from_name(name):
    """Step resolution in ps (one bit at the line rate of the bitstream), or None."""
    rate = line_rate_from_name(name)
    return 1000.0 / rate if rate else None

def find_bitstreams(directory, board=None):
    """Return {name: path to .bit} of the bitstreams of the board in directory that have their
    .hwh next to them. If the board is None (not detected), bitstreams of any supported board
    are returned. Files named otherwise are skipped."""
    found = {}
    for bit_file in sorted(Path(directory).glob("*.bit")):
        bit_board, _ = _split_bitstream_name(bit_file.stem)
        if bit_board is None or (board is not None and bit_board != board):
            continue
        if not bit_file.with_suffix(".hwh").exists():
            print(f"Skipping '{bit_file.name}': missing '{bit_file.with_suffix('.hwh').name}'")
            continue
        found[bit_file.stem] = bit_file
    return found

def lcm(a: int, b: int) -> int:
    return int(a * b / math.gcd(a, b))

def binary_array_to_integers(bits):
    """Convert a 0/1 numpy array into little-endian 32-bit integers.
       bits[0] is the earliest (LSB) within each 32-bit group."""
    n = len(bits)
    pad = (-n) % 32
    if pad:
        bits = np.concatenate([bits, np.zeros(pad, dtype=int)])
    ints = []
    # Little-endian within each 32-bit word: bit0 is LSB
    for i in range(0, len(bits), 32):
        word = 0
        # assemble 32 bits
        for b in range(32):
            word |= (int(bits[i + b]) & 1) << b
        ints.append(word)
    return ints

class zPulseOverlay(Overlay):
    def __init__(self, bitfile_name=None, **kwargs):
        """Construct a new zPulseOverlay

        bitfile_name: path to the bitstream file. Should have the .hwh file in the same directory as the .bit file with the same name.

        """
        super().__init__(bitfile_name, **kwargs)
        
        self.ch_player = {}
        self.ch_enable = {}
        self._ch_enabled = {}
        self.addr_limit = {}
        self.preemph = {}
        self.postemph = {}
        self.amplitude = {}
        self.phase_ctrl = {}
        self.phase_status = {}
        self._phase_target = {}
        # Check which DAC channels are enabled (from 0 to 7 based on DAC_ENABLED)
        for i in range(8):
            tx = getattr(self.tx_channels, f"tx_channel_{i}")
            self.ch_player[i] = self.memdict_to_view(f"tx_channels/tx_channel_{i}/axi_bram_ctrl_0")
            self.ch_enable[i] = tx.channel_ctrl_0.channel2[0]
            self._ch_enabled[i] = False
            self.addr_limit[i] = tx.channel_ctrl_0.channel1
            self.preemph[i] = tx.emphasis_ctrl_0.channel1
            self.postemph[i] = tx.emphasis_ctrl_0.channel2
            self.amplitude[i] = tx.voltage_ctr_0.channel1
            # Fine phase control (TX phase interpolator), only in bitstreams that include it
            if hasattr(tx, "phase_ctrl_0"):
                self.phase_ctrl[i] = tx.phase_ctrl_0.channel1
                self.phase_status[i] = tx.phase_ctrl_0.channel2
                self._phase_target[i] = 0

    def reset(self):
        self.reset_gpio.channel1[0].on()
        self.reset_gpio.channel1[0].off()
        
    def enable_channel(self, ch_index=None):
        if (isinstance(ch_index, int) and 0 <= ch_index <= 7):
            self.ch_enable[ch_index].on()
            self._ch_enabled[ch_index] = True
        
    def disable_channel(self, ch_index=None):
        if (isinstance(ch_index, int) and 0 <= ch_index <= 7):
            self.ch_enable[ch_index].off()
            self._ch_enabled[ch_index] = False

    def is_channel_enabled(self, ch_index):
        """True if the channel is enabled. Kept here because read() on the wire fails in older
        Pynq (AttributeError: '_val'), and it would also switch the wire to input."""
        return self._ch_enabled[ch_index]

    def has_phase_control(self, ch_index=None):
        """True if the fine phase offset of the channel can be set (not the reference channel)."""
        return ch_index in self.phase_ctrl and ch_index != PHASE_REF_CHANNEL

    def has_phase_status(self, ch_index=None):
        """True if the channel has a phase aligner (status and realign), reference channel included."""
        return ch_index in self.phase_status

    def set_phase(self, ch_index, codes):
        """Set the fine phase offset of a channel in TX PI codes (1/64 UI), relative to the
        phase reached by the automatic alignment. The setpoint is held in the PL, so it
        survives reset() (which clears the AXI GPIOs)."""
        if not self.has_phase_control(ch_index):
            raise ValueError(f"Channel {ch_index} has no phase control (channel {PHASE_REF_CHANNEL} is the reference)")
        codes = int(codes)
        if not 0 <= codes <= PHASE_MAX_CODES:
            raise ValueError(f"Phase must be between 0 and {PHASE_MAX_CODES} codes")
        self._phase_target[ch_index] = codes
        self.phase_ctrl[ch_index].write(codes | PHASE_APPLY, 0xFFFFFFFF)

    def get_phase_status(self, ch_index):
        status = self.phase_status[ch_index].read()
        return {
            "offset": status & 0xFF,
            "raw": (status >> 8) & 0x7F,
            "aligned": bool(status >> 16 & 1),
            "busy": bool(status >> 17 & 1),
            "tx_reset_done": bool(status >> 18 & 1),
        }

    def _phase_pulse(self, ch_index, flag):
        target = self._phase_target[ch_index]
        self.phase_ctrl[ch_index].write(target | flag, 0xFFFFFFFF)
        self.phase_ctrl[ch_index].write(target | PHASE_APPLY, 0xFFFFFFFF)

    def fine_realign_phase(self, ch_index, timeout=1.0):
        """Redo only the fine alignment of a channel to the half-response of its phase detector.
        The fine alignment starts from the current PI position, so the offset is first brought
        back to 0 (otherwise the search walks back up to 4 UI, about 1 ms per step); the target
        is re-applied once the channel is aligned again."""
        target = self._phase_target[ch_index]
        self.phase_ctrl[ch_index].write(PHASE_APPLY, 0xFFFFFFFF)
        deadline = time.monotonic() + timeout
        while True:
            status = self.get_phase_status(ch_index)
            if status["offset"] == 0 and not status["busy"]:
                break
            if time.monotonic() > deadline:
                self.phase_ctrl[ch_index].write(target | PHASE_APPLY, 0xFFFFFFFF)
                raise TimeoutError(f"Channel {ch_index}: phase offset did not return to 0")
            time.sleep(0.001)
        self._phase_pulse(ch_index, PHASE_REALIGN)

    def realign_phase(self, ch_index):
        """Restart the automatic alignment of a channel (the phase offset is re-applied afterwards)."""
        self._phase_pulse(ch_index, PHASE_RESET)

    def memdict_to_view(self, ip, dtype='uint32'):
        """ Configures access to internal memory via MMIO"""
        # Newer Pynq lists the AXI BRAM controllers in mem_dict, older versions in ip_dict
        mem_info = self.mem_dict[ip] if ip in self.mem_dict else self.ip_dict[ip]
        ipmmio = MMIO(mem_info["phys_addr"], mem_info["addr_range"])
        return ipmmio.array[0:ipmmio.length].view(dtype)
    
    def send_waveform_to_memory(self, ch_idx, waveform):
        period = len(waveform)
        repetition_factor = int(lcm(period, MEMORY_WIDTH) / period)
        extended_waveform = np.tile(waveform, repetition_factor)
        int_waveform_to_memory = binary_array_to_integers(extended_waveform)
        addr_limit = len(int_waveform_to_memory)
        # Depends on the board, the size of each channel memory comes from the .hwh
        if addr_limit > len(self.ch_player[ch_idx]):
            raise ValueError(f"Waveform does not fit in the memory of channel {ch_idx}: "
                             f"needs {addr_limit * 4} bytes, has {self.ch_player[ch_idx].nbytes}")
        self.ch_player[ch_idx][:addr_limit] = int_waveform_to_memory
        self.addr_limit[ch_idx].write(addr_limit * 4 - MEMORY_WIDTH//8, 0xFFFFFFF)
    
