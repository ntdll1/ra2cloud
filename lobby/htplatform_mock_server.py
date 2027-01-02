#!/usr/bin/env python3
"""Deterministic zero-dependency offline HTPlatform wire-level mock server.

Implements the native HTPlatform protocol documented in
``docs/htplatform-lobby-protocol.md`` strictly for offline unit, integration,
and CI regression testing (zero external dependencies, zero live network calls,
zero real credentials or copyrighted assets):

1. HP-Socket ``CTcpPackClient`` 4-byte Little-Endian TCP framing
   (``PackHeaderFlag = 0x0000``, ``MaxPackSize = 262144``).
2. Pure-Python Protobuf v3 wire encoder/decoder covering ``NetBag``
   (``mtype 100..110``), ``NetBagReturn`` (``mtype 301..315``),
   ``google.protobuf.Any``, and ``UpdateData``.
3. Authoritative ``UTF-8`` wire encoding for all ``NetBag`` / ``NetBagReturn``
   ``bytes`` text fields and ``MD5(UTF-8(password))`` login hashing (verified in
   ``HTEsport.Client.exe`` ``0x4d7128`` / ``0x4d7168`` / ``0x52e080``), with
   strict ``UTF-8``-first -> ``GB18030`` fallback decoding.
4. Multi-gateway TCP cluster with configurable per-gateway simulated RTT,
   shared session token store, login/QR/first-nickname setup, presence sync
   (``mtype=105``), fast reconnect re-bind (``mtype=106, key=21``), and
   graceful logout (``mtype=106, key=22``).
5. Multi-partition (``roomsvrid``) massive ``_304RoomList`` snapshots, high-rate
   churn burst generator, unlisted room-number lookup (``fakeroomid -> roomid``),
   and a reference Section 5.4 anti-jitter room directory coalescer.
6. Full 8-slot room lifecycle (``101`` create, ``103`` join, ``302`` roominfo,
   ``303`` roomevent ``1..29``, ``102`` mutations ``0x1F..0x34``, ``104``
   refresh/quit, ``305`` gameStart, perspective-rotated ``spawn.ini`` synthesis,
   and local UDP tunnel packet relay).
7. Companion local HTTP server for ``.map`` / ``.ra2mp`` downloads, WeChat QR
   mock login tickets, and deterministic test state inspection / injection.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import lzma
import os
import re
import socket
import struct
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import zlib

# ---------------------------------------------------------------------------
# 0. Constants & Protocol Enumerations
# ---------------------------------------------------------------------------

HP_PACK_HEADER_FLAG_MASK = 0xFFC00000
HP_PACK_LENGTH_MASK = 0x003FFFFF
HP_MAX_PACK_SIZE = 0x00040000  # 262,144 bytes (256 KiB)

TYPE_URL_PREFIX = "type.googleapis.com/"

DEFAULT_PROTOCOL_VERSION_INT = 50
DEFAULT_CLIENT_VER = str(DEFAULT_PROTOCOL_VERSION_INT)
LOWER_MD5_HEX_RE = re.compile(r"^[0-9a-f]{32}$")
CLIENTVER_INT_RE = re.compile(r"^[0-9]+$")

# Client -> Server mtypes
MTYPE_C2G_LOGIN = 100
MTYPE_C2G_CREATE_ROOM = 101
MTYPE_C2G_CHANGE_PARAM_ROOM = 102
MTYPE_C2G_JOIN_ROOM = 103
MTYPE_C2G_NOTIFY_MESSAGE = 104
MTYPE_C2G_STATUS_CHANGED = 105
MTYPE_C2G_GLOBAL_OP = 106
MTYPE_C2G_MAP_RECORD_OP = 107
MTYPE_C2G_FRIEND_OP = 108
MTYPE_C2G_PROFILE_OP = 109
MTYPE_C2G_PRELOGIN_OP = 110

# Server -> Client mtypes
MTYPE_G2C_LOGIN_RETURN = 301
MTYPE_R2G_ROOM_INFO = 302
MTYPE_R2G_ROOM_EVENT = 303
MTYPE_R2G_ROOM_LIST = 304
MTYPE_R2G_GAME_START = 305
MTYPE_G2C_UPDATE_DATA = 306
MTYPE_G2C_GENERIC_RETURN = 307
MTYPE_G2C_FRIEND_LISTS = 308
MTYPE_G2C_MAIL_LISTS = 309
MTYPE_G2C_BLACK_LISTS = 310
MTYPE_G2C_MAP_DATA = 311
MTYPE_G2C_GAME_RECORD = 312
MTYPE_G2C_MY_INFO = 313
MTYPE_G2C_BAGS_RETURN = 314
MTYPE_G2C_DYNAMIC_DATA = 315

# g2c_LoginReturn.r_loginres
LOGIN_RES_PASSWORD_ERROR = 0
LOGIN_RES_SUCCESS = 1
LOGIN_RES_BANNED = 2
LOGIN_RES_NEED_VERIFY = 3

# Presence status (c2g_StatusChanged / FriendsInfo.status)
PRESENCE_IN_LOBBY = 0
PRESENCE_IN_ROOM = 1
PRESENCE_IN_GAME = 2
PRESENCE_AWAY = 3
PRESENCE_OFFLINE = 4

# g2c_FriendLists.MSGType (1..7 verified from native jump table @ 0x0230aca0)
FRIEND_MSG_SET_LIST = 1
FRIEND_MSG_ADD_FRIEND = 2
FRIEND_MSG_REMOVE_FRIEND = 3
FRIEND_MSG_UPDATE_FRIEND = 4
FRIEND_MSG_NEW_CHAT = 5
FRIEND_MSG_INVITED = 6
FRIEND_MSG_REMARK_UPDATED = 7

# r2g_roomevent.eventid (1..29 verified from native jump table @ 0x0230abe8, base 0x52aa66)
ROOM_EVENT_HOST_DISBANDED = 1
ROOM_EVENT_KICKED = 2
ROOM_EVENT_DISBAND_EXTENDED = 3
ROOM_EVENT_NOOP_4 = 4
ROOM_EVENT_NOOP_5 = 5
ROOM_EVENT_NOOP_6 = 6
ROOM_EVENT_DUP_LOCATION = 7
ROOM_EVENT_DUP_COLOR = 8
ROOM_EVENT_DUP_SIDE = 9
ROOM_EVENT_NOT_READY = 10
ROOM_EVENT_PRELAUNCH_HANDSHAKE = 11  # @ 0x52b48c: eventint=humanCount (<=1 -> key=42 valstr="0"; >1 -> HTTP /request + key=42)
ROOM_EVENT_STARTING = 12
ROOM_EVENT_FULL_OR_STARTED = 13
ROOM_EVENT_NOT_FOUND = 14
ROOM_EVENT_TOO_MANY_PLAYERS = 15
ROOM_EVENT_CHAT = 16
ROOM_EVENT_DISBAND_CAPTCHA = 17      # @ 0x52b136 -> 0x51c59c: eventtext = raw captcha image bytes
ROOM_EVENT_DISBAND_EXTEND_RESULT = 18  # @ 0x52b01a: eventint == 1 success, else failed
ROOM_EVENT_DISBAND_EXTEND_FAILED = 18  # Backward-compatible alias
ROOM_EVENT_BLACKLISTED_OR_KICKED = 19
ROOM_EVENT_EXP_UPDATED = 20          # @ 0x52af75 -> 0x517874: eventint = updated user EXP
ROOM_EVENT_WRONG_PASSWORD = 21
ROOM_EVENT_UI_CALLBACK_22 = 22       # @ 0x52aea9: [0x28dd97c]+0x14 delegate callback
ROOM_EVENT_ANNOUNCEMENT = 23
ROOM_EVENT_SIDE_BAN_CONFLICT = 24    # @ 0x52ac88: France/Yuri/Korea simultaneous map ban conflict
ROOM_EVENT_CREATE_COMPLIANCE = 25    # @ 0x52ac71 -> 0x5434f0: create-room compliance callback
ROOM_EVENT_EXP_LIMIT = 26
ROOM_EVENT_UI_CALLBACK_27 = 27       # @ 0x52aba5: [0x28dd97c]+0x18 delegate callback
ROOM_EVENT_DISBAND_WARNING = 28
ROOM_EVENT_MAP_DISABLED = 29

# r2g_roominfo.datatype (_302RoomInfo @ 0x52a940 -> 0x51d008 / 0x51d0d8 / 0x51d220 / 0x51d2a4)
ROOM_INFO_DATATYPE_SLOT_MIN = 0
ROOM_INFO_DATATYPE_SLOT_MAX = 7
ROOM_INFO_DATATYPE_FULL = 20         # 0x14: Full 8-slot room snapshot
ROOM_INFO_DATATYPE_PARAMS_ONLY = 21  # 0x15: Incremental 29-int params-only update (players/map empty)
ROOM_INFO_DATATYPE_MAP_ONLY = 22     # 0x16: Incremental map/gamemode/maptype-only update (players/params empty)

# r2g_roominfo.playerinfo.occupied & isai & side/color/location sentinels (@ 0x51facc..0x52038c, 0x528fa0..0x529ee4)
SLOT_OCCUPIED_OPEN = 0
SLOT_OCCUPIED_ACTIVE = 1
SLOT_OCCUPIED_CLOSED = 2

SLOT_ISAI_HUMAN_OR_NONE = -1
SLOT_ISAI_HARD = 0
SLOT_ISAI_NORMAL = 1
SLOT_ISAI_EASY = 2

SIDE_SPECTATOR = 10
SIDE_RANDOM_ALL = 20
SIDE_RANDOM_ALLIES = 21
SIDE_RANDOM_SOVIET = 22
COLOR_RANDOM = 20
LOCATION_RANDOM = 20

# In-room c2g_ChangeParam keys (mtype = 102, verified @ 0x517aba..0x51f350, 0x54c394..0x54cc8c)
ROOM_KEY_SIDE = 31           # 0x1F: valint1=slotIndex(0..7), valint2=sideId(0..10, 20..22)
ROOM_KEY_COLOR = 32          # 0x20: valint1=slotIndex(0..7), valint2=colorId(0..7, 20)
ROOM_KEY_LOCATION = 33       # 0x21: valint1=slotIndex(0..7), valint2=locationId(0..7, 20)
ROOM_KEY_TEAM = 34           # 0x22: valint1=slotIndex(0..7), valint2=teamId(0..4)
ROOM_KEY_GUEST_READY = 35    # 0x23: Guest toggle Ready/Unready (@ 0x51b909: valint1=mySlotIndex, valint2=1)
ROOM_KEY_CHANGE_MAP = 36     # 0x24: Host change map / mode (@ 0x51bc4c / 0x51f350)
ROOM_KEY_SLOT_ADMIN = 38     # 0x26: Host NickMenuSelect (@ 0x51a636: valint1=slotIndex, valint2=1..5)
ROOM_KEY_PARAM_CHECK = 39    # 0x27: Host toggle checkbox rule (@ 0x5195dd: valint1=paramIndex, valint2=0/1)
ROOM_KEY_PARAM_RULE = 39     # Alias for ROOM_KEY_PARAM_CHECK
ROOM_KEY_PARAM_COMBO = 40    # 0x28: Host change numeric rule (@ 0x51b7c3: valint1=paramIndex, valint2=value)
ROOM_KEY_CONFIRM_START = 42  # 0x2A: Host Step-2 Start confirm after eventid=11 (@ 0x562f7c valstr="0" / @ 0x52b754 tunnel ports)
ROOM_KEY_EXTEND_CODE = 42    # Backward-compatible alias for key = 42
ROOM_KEY_START_MATCH = 43    # 0x2B: Host Step-1 Start Match (@ 0x51bb34: valint1=isAres, valint2=0) -> 303 eventid=11
ROOM_KEY_SYNC_MAP_INFO = 44  # 0x2C: Host OnMapLoaded sync (@ 0x51f25f: valstr=title, valint1=maxPlayers, valint2=hasINI, valint3=isAres)
ROOM_KEY_GAME_END = 45       # 0x2D: Match exited / return to room (@ 0x517aba)
ROOM_KEY_CHAT = 46           # 0x2E: In-room chat (@ 0x518277: valstr=UTF-8 text <= 30 chars, 2.0s cooldown)
ROOM_KEY_ANNOUNCE = 49       # 0x31: Host VIP room announcement (@ 0x54c4a9: valstr=UTF-8 text <= 20 chars)
ROOM_KEY_CLOSE_EMPTY = 50    # 0x32: Host close all empty slots (@ 0x54c818)
ROOM_KEY_TO_PUBLIC = 52      # 0x34: Host convert private room to public (@ 0x54cc8c)

ROOM_ANNOUNCE_MAX_CHARS = 20
ROOM_CHAT_MAX_CHARS = 30
ROOM_CHAT_COOLDOWN_SEC = 2.0

# Host slot admin action codes for key = 38 (NickMenuSelect @ 0x51a3e0..0x51a636: valint1 = slotIndex, valint2 = 1..5)
SLOT_ACTION_OPEN = 1           # Open closed slot, remove AI, or kick human -> occupied=0, isai=-1
SLOT_ACTION_CLOSE = 2          # Close open slot, remove AI, or kick human -> occupied=2, isai=-1
SLOT_ACTION_ADD_AI_EASY = 3    # Add Easy AI -> occupied=1, uid=0, isai=2
SLOT_ACTION_ADD_AI_NORMAL = 4  # Add Normal AI -> occupied=1, uid=0, isai=1
SLOT_ACTION_ADD_AI_HARD = 5    # Add Hard AI -> occupied=1, uid=0, isai=0

# Global lobby / session keys (mtype = 106)
GLOBAL_KEY_SET_NICK = 1
GLOBAL_KEY_HALL_CHAT = 15
GLOBAL_KEY_HALL_INVITE = 16
GLOBAL_KEY_CHECK_ROOM_NAME = 17
GLOBAL_KEY_RECONNECT_REBIND = 21
GLOBAL_KEY_LOGOUT = 22

# Friend / social keys (mtype = 108)
FRIEND_KEY_ADD = 2
FRIEND_KEY_SEND_CHAT = 3
FRIEND_KEY_DELETE = 4
FRIEND_KEY_SET_REMARK = 5
FRIEND_KEY_ACCEPT = 6
FRIEND_KEY_ROOM_INVITE = 7
FRIEND_KEY_QUERY_BLACKLIST = 8
FRIEND_KEY_SET_BLACKLIST = 9

RA2MP_PASSWORD = "Ra2mpMAP!"            # GetRa2mpPassword @ 0x522810 -> DES key ce864cb60eb2820a
RA2MP_V4_PASSWORD = "!qP6)93z"          # Binkw64.dll @ 0x10044441 -> DES key 848e0a6c949ccc5e
RA2MP_V5_PASSWORD = "9-Pm6!pQ"          # Binkw64.dll -> DES key 9cb40ab66c840e8a
RA2MP_V6_PASSWORD = "!W5]j0Um"          # Binkw64.dll -> DES key 84eaacba560caab6
RA2MP_BINKW64_ZLIB_MAGIC = 0x033E0F0D   # Binkw64.dll @ 0x1001f86c EasyLanguage zlib header magic
RA2MP_WIN_MPDAT_PASSWORD = "159-*3PL"   # Windows-only mp.dat re-encrypt @ 0x527483 -> 8cac9cb454cc0a32
RA2MP_KEY_PREFIX = RA2MP_WIN_MPDAT_PASSWORD

# Authoritative mtype=306 UpdateData primary/backup CDN base URLs & sentinel entries
# (_306UpdateDataRecv @ 0x52c26c, AutoUpdater.UpdateFunc @ 0x563d80, CheckUpdateUrl @ 0x5142ac,
# CheckMapUrl @ 0x514314, ProbeURL @ 0x514e20, CopySpawner @ 0x5283d0):
HT_PRIMARY_UPDATE_URL = "http://update.htplat.com/"
HT_BACKUP_UPDATE_URL = "http://8.140.28.142:90/"
HT_PRIMARY_MAP_URL = "https://mapdown.htplat.com/"
HT_BACKUP_MAP_URL = "http://8.140.28.142:91/"

HT_PICKBOX_SENTINEL_PATH = "\\RA2\\INI2\\PickBox.ini"
HT_PICKBOX50_CRC32 = 0xF67582F3
HT_PICKBOX50_DOWN = "30/PickBox50.7z"

HT_INSTALLN_SENTINEL_PATH = "\\RA2\\Res\\InstallN.dat"
HT_INSTALLN89_CRC32 = 0xB3EDE000
HT_INSTALLN89_DOWN = "22/InstallN89.7z"

HT_INI2_BUNDLE_FILENAMES: tuple[str, ...] = (
    "Allies Allowed.ini",
    "Brutal AI.ini",
    "Cooperative.ini",
    "Land Rush.ini",
    "Meat Grinder.ini",
    "Megawealth.ini",
    "Naval War.ini",
    "No Dog Engi Eat.ini",
    "No Spawn Previews.ini",
    "No_France.ini",
    "No_Spy.ini",
    "No_Yuri.ini",
    "PickBox.ini",
    "RepairGameBUG.ini",
    "Standard.ini",
    "Team Alliance.ini",
    "Unholy Alliance.ini",
    "Weeder.ini",
    "nmap.ini",
)

# Unified Engine Variant enum across _304RoomList (tag 5), c2g_CreateRoom (tag 5),
# _302RoomInfo (tag 4), mtype=102 key=36 (valint2), and _305GameStart (tag 3 GameMode):
HT_ENGINE_MODE_RA2_CLASSIC = 1   # Classic RA2 ('ra' -> Ra2Mode=Yes, spawner.xdp)
HT_ENGINE_MODE_YR = 2            # Yuri's Revenge ('yr' -> Ra2Mode=No, spawner.xdp)
HT_ENGINE_MODE_GONGHUI = 4       # GongHui Mod ('gh' -> MODGH.dat / spawner_GH2.xdp, unsupported on iPadOS)

# Exact 2 pre-bundled extensionless base maps in htesport.beta.1.0.1.1.exe RA2/Map/Official/
# (out of 174 official 40-char map keys, 172 return HTTP 200 <key>.7z on CDN and only these 2 return 404):
HT_BUNDLED_OFFICIAL_MAPS: dict[str, tuple[int, int]] = {
    "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde": (246957, 0x1D78194A),
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": (116383, 0xBC483AB8),
}

# v2.0 Pure-Code On-Demand HTTP 206 Range Extraction Constants for htesport.beta.1.0.1.1.exe:
HT_INSTALLER_CDN_URL = "https://ndown.ra2ol.com/htesport.beta.1.0.1.1.exe"
HT_INSTALLER_RANGE_START = 845824
HT_INSTALLER_RANGE_END = 21359999
HT_INSTALLER_ZLB_MAGIC = b"zlb\x1a"
# key -> (uncompressed_start, uncompressed_end, expected_len, expected_crc32_ieee)
HT_INSTALLER_BUNDLED_MAP_SLICES: dict[str, tuple[int, int, int, int]] = {
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": (47903472, 48019855, 116383, 0xBC483AB8),
    "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde": (48019855, 48266812, 246957, 0x1D78194A),
}

DEFAULT_PARAMS_29 = [
    1,  # [0] ShortGame = Yes
    0,  # [1] Crates = No
    1,  # [2] BuildOffAlly = Yes
    1,  # [3] Superweapons = Yes
    0,  # [4] Brutal AI = Off
    1,  # [5] MCVRedeploy = Yes
    0,  # [6] MultiEngineer = No
    1,  # [7] BridgeDestroy = Yes
    1,  # [8] AlliesAllowed = Yes
    0,  # [9] No Spawn Previews = Off
    0,  # [10] No Dog Engi Eat = Off
    0, 0, 0, 0, 0,
    0,  # [16] Reserved Standard.ini no-op
    1,  # [17] No_France = On
    0,  # [18] .ra2mp ck1i.txt checkbox 1
    0,  # [19] .ra2mp ck2i.txt checkbox 2
    0, 0, 0, 0,
    0,  # [24] game_version = 0
    0,  # [25] ally_repair = false
    0,  # [26] UnitCount = 0
    10000,  # [27] Credits = 10000
    1,  # [28] GameSpeed = 1
]

# Full 30-element params vector including params[29] ([ecx+0x7c] @ 0x5271f4 / 0x528b36 -> i<params[29]+1>.ini)
DEFAULT_PARAMS_30 = [*DEFAULT_PARAMS_29, 0]

GAME_MODE_INI_NAMES = {
    0: "Standard.ini",
    1: "Standard.ini",
    2: "Standard.ini",
    3: "Cooperative.ini",
    4: "Unholy Alliance.ini",
    5: "Megawealth.ini",
    6: "Land Rush.ini",
    7: "Meat Grinder.ini",
    8: "Naval War.ini",
    9: "Team Alliance.ini",
    10: "Standard.ini",
    11: "PickBox.ini",
    12: "Weeder.ini",
}


# ---------------------------------------------------------------------------
# 1. UTF-8 Wire Text Codec (with GB18030 Fallback) & HP-Socket Framing
# ---------------------------------------------------------------------------

def encode_wire_text(text: str | bytes | None) -> bytes:
    """Encode a Python str into authoritative UTF-8 NetBag wire bytes (@ 0x4d7128)."""
    if text is None:
        return b""
    if isinstance(text, bytes):
        return text
    return text.encode("utf-8")


def decode_wire_text(raw: bytes | str | None) -> str:
    """Decode wire bytes strictly trying valid UTF-8 first (@ 0x4d7168), then GB18030 fallback."""
    if raw is None:
        return ""
    if isinstance(raw, str):
        return raw
    if not raw:
        return ""
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("gb18030", errors="replace")


def encode_gb(text: str | bytes | None) -> bytes:
    """Encode a Python str into legacy GB18030/GBK bytes (local INI / fallback test helper)."""
    if text is None:
        return b""
    if isinstance(text, bytes):
        return text
    return text.encode("gb18030", errors="replace")


def decode_gb(raw: bytes | str | None) -> str:
    """Backward-compatible alias for decode_wire_text (strict UTF-8 first, GB18030 fallback)."""
    return decode_wire_text(raw)


def md5_password_hex(password: str | bytes) -> str:
    """Hash UTF-8 password bytes into a 32-char lowercase MD5 hex string (@ 0x52e080)."""
    return hashlib.md5(encode_wire_text(password)).hexdigest().lower()


def is_zlib_wrapped(raw: bytes) -> bool:
    """Return True when raw starts with a valid RFC 1950 zlib header (e.g. 0x78 0x9C)."""
    if len(raw) < 6:
        return False
    cmf = raw[0]
    flg = raw[1]
    if (cmf & 0x0F) != 8 or (cmf >> 4) > 7:
        return False
    return (((cmf << 8) | flg) % 31) == 0


def compress_roomlist_databytes(raw_roomlist: bytes) -> bytes:
    """Compress serialized r2g_roomlist bytes with RFC 1950 zlib for NetBagReturn.databytes."""
    return zlib.compress(raw_roomlist)


def decompress_databytes_if_zlib(raw: bytes) -> bytes:
    """Decompress RFC 1950 zlib-wrapped databytes (@ 0x522c98); pass through raw bytes."""
    if is_zlib_wrapped(raw):
        try:
            return zlib.decompress(raw)
        except zlib.error:
            return raw
    return raw


def extract_roomlist_payload(netbag_return: dict) -> bytes:
    """Extract and decompress r2g_roomlist bytes from NetBagReturn (databytes or Any fallback)."""
    databytes = netbag_return.get("databytes", b"")
    if databytes:
        return decompress_databytes_if_zlib(databytes)
    return netbag_return.get("any_bytes", b"")


def pack_hpsocket_frame(payload: bytes) -> bytes:
    """Frame a serialized Protobuf payload with a 4-byte LE HP-Socket header."""
    length = len(payload)
    if length <= 0 or length > HP_MAX_PACK_SIZE:
        raise ValueError(f"Invalid HP-Socket pack size: {length}")
    return struct.pack("<I", length) + payload


class HPSocketFrameStreamDecoder:
    """Stateful stream decoder for HP-Socket CTcpPackClient (flag=0, max=256KiB)."""

    def __init__(self, max_pack_size: int = HP_MAX_PACK_SIZE):
        self.max_pack_size = max_pack_size
        self._buf = bytearray()

    def feed(self, chunk: bytes) -> list[bytes]:
        if not chunk:
            return []
        self._buf.extend(chunk)
        frames: list[bytes] = []
        while len(self._buf) >= 4:
            header = struct.unpack_from("<I", self._buf, 0)[0]
            flags = header & HP_PACK_HEADER_FLAG_MASK
            if flags != 0:
                raise ValueError(f"Unexpected HP-Socket PackHeaderFlag bits: {hex(flags)}")
            length = header & HP_PACK_LENGTH_MASK
            if length == 0 or length > self.max_pack_size:
                raise ValueError(f"Invalid HP-Socket frame length: {length}")
            if len(self._buf) < 4 + length:
                break
            payload = bytes(self._buf[4 : 4 + length])
            del self._buf[: 4 + length]
            frames.append(payload)
        return frames


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("Socket closed while reading frame")
        buf.extend(chunk)
    return bytes(buf)


def recv_hpsocket_frame(sock: socket.socket) -> bytes:
    hdr = recv_exact(sock, 4)
    header = struct.unpack("<I", hdr)[0]
    if (header & HP_PACK_HEADER_FLAG_MASK) != 0:
        raise ValueError(f"Non-zero HP-Socket header flag: {hex(header)}")
    length = header & HP_PACK_LENGTH_MASK
    if length == 0 or length > HP_MAX_PACK_SIZE:
        raise ValueError(f"Out-of-range HP-Socket length: {length}")
    return recv_exact(sock, length)


# ---------------------------------------------------------------------------
# 2. Zero-Dependency Protobuf v3 Wire Codec for NetBag.proto & Update.proto
# ---------------------------------------------------------------------------

def _encode_varint(value: int) -> bytes:
    if value < 0:
        # Protobuf int32/int64 negative values use 64-bit two's-complement (10 bytes).
        value &= (1 << 64) - 1
    out = bytearray()
    while True:
        b = value & 0x7F
        value >>= 7
        if value:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def _decode_varint(buf: bytes, offset: int) -> tuple[int, int]:
    result = 0
    shift = 0
    pos = offset
    while True:
        if pos >= len(buf):
            raise ValueError("Truncated varint in Protobuf payload")
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not (b & 0x80):
            return result, pos
        shift += 7
        if shift >= 70:
            raise ValueError("Malformed varint (>10 bytes)")


def _as_int32(val: int) -> int:
    val &= 0xFFFFFFFF
    return val - 0x100000000 if (val & 0x80000000) else val


def _as_int64(val: int) -> int:
    val &= 0xFFFFFFFFFFFFFFFF
    return val - 0x10000000000000000 if (val & 0x8000000000000000) else val


def _as_uint32(val: int) -> int:
    return val & 0xFFFFFFFF


def pb_field_varint(field_no: int, value: int, emit_default: bool = False) -> bytes:
    if value == 0 and not emit_default:
        return b""
    return _encode_varint((field_no << 3) | 0) + _encode_varint(value)


def pb_field_bool(field_no: int, value: bool) -> bytes:
    if not value:
        return b""
    return _encode_varint((field_no << 3) | 0) + b"\x01"


def pb_field_bytes(field_no: int, raw: bytes, emit_default: bool = False) -> bytes:
    if not raw and not emit_default:
        return b""
    return _encode_varint((field_no << 3) | 2) + _encode_varint(len(raw)) + raw


def pb_field_string(field_no: int, text: str) -> bytes:
    if not text:
        return b""
    return pb_field_bytes(field_no, text.encode("utf-8"))


def pb_field_packed_int32(field_no: int, values: list[int]) -> bytes:
    if not values:
        return b""
    packed = b"".join(_encode_varint(int(v)) for v in values)
    return pb_field_bytes(field_no, packed, emit_default=True)


def pb_parse_fields(buf: bytes) -> dict[int, list[tuple[int, int | bytes]]]:
    """Parse raw Protobuf message bytes into {field_number: [(wire_type, val), ...]}."""
    fields: dict[int, list[tuple[int, int | bytes]]] = {}
    pos = 0
    end = len(buf)
    while pos < end:
        tag, pos = _decode_varint(buf, pos)
        field_no = tag >> 3
        wire_type = tag & 0x07
        if field_no <= 0:
            raise ValueError(f"Invalid Protobuf field number: {field_no}")
        if wire_type == 0:
            val, pos = _decode_varint(buf, pos)
            fields.setdefault(field_no, []).append((0, val))
        elif wire_type == 2:
            length, pos = _decode_varint(buf, pos)
            if pos + length > end:
                raise ValueError("Truncated length-delimited Protobuf field")
            raw = buf[pos : pos + length]
            pos += length
            fields.setdefault(field_no, []).append((2, raw))
        elif wire_type == 5:
            if pos + 4 > end:
                raise ValueError("Truncated 32-bit Protobuf field")
            val = struct.unpack_from("<I", buf, pos)[0]
            pos += 4
            fields.setdefault(field_no, []).append((5, val))
        elif wire_type == 1:
            if pos + 8 > end:
                raise ValueError("Truncated 64-bit Protobuf field")
            val = struct.unpack_from("<Q", buf, pos)[0]
            pos += 8
            fields.setdefault(field_no, []).append((1, val))
        else:
            raise ValueError(f"Unsupported Protobuf wire_type: {wire_type}")
    return fields


def _get_int32(fields: dict, fn: int, default: int = 0) -> int:
    entries = fields.get(fn)
    if not entries:
        return default
    return _as_int32(int(entries[-1][1]))


def _get_uint32(fields: dict, fn: int, default: int = 0) -> int:
    entries = fields.get(fn)
    if not entries:
        return default
    return _as_uint32(int(entries[-1][1]))


def _get_int64(fields: dict, fn: int, default: int = 0) -> int:
    entries = fields.get(fn)
    if not entries:
        return default
    return _as_int64(int(entries[-1][1]))


def _get_bool(fields: dict, fn: int, default: bool = False) -> bool:
    entries = fields.get(fn)
    if not entries:
        return default
    return bool(entries[-1][1])


def _get_bytes(fields: dict, fn: int) -> bytes:
    entries = fields.get(fn)
    if not entries:
        return b""
    val = entries[-1][1]
    return val if isinstance(val, bytes) else b""


def _get_utf8(fields: dict, fn: int) -> str:
    return _get_bytes(fields, fn).decode("utf-8", errors="replace")


def _get_wire_str(fields: dict, fn: int) -> str:
    return decode_wire_text(_get_bytes(fields, fn))


def _get_gb_str(fields: dict, fn: int) -> str:
    return _get_wire_str(fields, fn)


def _get_repeated_int32(fields: dict, fn: int) -> list[int]:
    """Support both proto3 packed (wire_type=2) and unpacked (wire_type=0) repeated int32."""
    out: list[int] = []
    for wt, val in fields.get(fn, []):
        if wt == 0:
            out.append(_as_int32(int(val)))
        elif wt == 2 and isinstance(val, bytes):
            pos = 0
            while pos < len(val):
                item, pos = _decode_varint(val, pos)
                out.append(_as_int32(item))
    return out


def _get_repeated_bytes(fields: dict, fn: int) -> list[bytes]:
    return [val for wt, val in fields.get(fn, []) if wt == 2 and isinstance(val, bytes)]


def pack_any(type_name: str, payload: bytes) -> bytes:
    type_url = type_name if "/" in type_name else (TYPE_URL_PREFIX + type_name)
    return pb_field_string(1, type_url) + pb_field_bytes(2, payload)


def unpack_any(raw_any: bytes) -> tuple[str, bytes]:
    if not raw_any:
        return "", b""
    f = pb_parse_fields(raw_any)
    type_url = _get_utf8(f, 1)
    short_name = type_url.rsplit("/", 1)[-1] if "/" in type_url else type_url
    return short_name, _get_bytes(f, 2)


# --- Outer Envelopes ---

def encode_netbag(
    mtype: int,
    any_type: str = "",
    any_payload: bytes = b"",
    *,
    uid: int = 0,
    token: bytes | str = b"",
    timestamp: int | None = None,
    crc: int = 0,
    clientver: str = DEFAULT_CLIENT_VER,
) -> bytes:
    ts = int(time.time()) if timestamp is None else int(timestamp)
    tok_bytes = encode_wire_text(token) if isinstance(token, str) else token
    parts = [
        pb_field_varint(1, mtype),
        pb_field_varint(2, uid),
        pb_field_bytes(3, tok_bytes),
        pb_field_varint(4, ts),
    ]
    if any_type:
        parts.append(pb_field_bytes(5, pack_any(any_type, any_payload), emit_default=True))
    parts.append(pb_field_varint(6, crc))
    parts.append(pb_field_bytes(7, encode_wire_text(clientver)))
    return b"".join(parts)


def decode_netbag(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    any_name, any_bytes = unpack_any(_get_bytes(f, 5))
    return {
        "mtype": _get_int32(f, 1),
        "uid": _get_int32(f, 2),
        "token": _get_bytes(f, 3),
        "token_str": decode_wire_text(_get_bytes(f, 3)),
        "timestamp": _get_int64(f, 4),
        "any_type": any_name,
        "any_bytes": any_bytes,
        "crc": _get_int32(f, 6),
        "clientver": _get_wire_str(f, 7),
    }


def encode_netbag_return(
    mtype: int,
    any_type: str = "",
    any_payload: bytes = b"",
    *,
    databytes: bytes = b"",
    extra: int = 0,
) -> bytes:
    parts = [pb_field_varint(1, mtype)]
    if any_type:
        parts.append(pb_field_bytes(2, pack_any(any_type, any_payload), emit_default=True))
    parts.append(pb_field_bytes(3, databytes))
    parts.append(pb_field_varint(4, extra))
    return b"".join(parts)


def decode_netbag_return(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    any_name, any_bytes = unpack_any(_get_bytes(f, 2))
    return {
        "mtype": _get_int32(f, 1),
        "any_type": any_name,
        "any_bytes": any_bytes,
        "databytes": _get_bytes(f, 3),
        "extra": _get_int32(f, 4),
    }


# --- Client -> Server Inner Messages ---

def encode_c2g_login(
    username: str,
    password: str,
    *,
    verifycode: str = "",
    machinecode: str = "0123456789abcdef0123456789abcdef",
    sku: str = "",
    system: int = 0,
    systemver: str = "",
    systemmaxmemory: int = 0,
    systemvideo: str = "",
    hash_password: bool = True,
) -> bytes:
    wire_pw = (
        password
        if (not hash_password or LOWER_MD5_HEX_RE.match(password))
        else md5_password_hex(password)
    )
    return b"".join([
        pb_field_bytes(1, encode_wire_text(username)),
        pb_field_bytes(2, encode_wire_text(wire_pw)),
        pb_field_bytes(3, encode_wire_text(verifycode)),
        pb_field_bytes(4, encode_wire_text(machinecode)),
        pb_field_bytes(5, encode_wire_text(sku)),
        pb_field_varint(6, system),
        pb_field_bytes(7, encode_wire_text(systemver)),
        pb_field_varint(8, systemmaxmemory),
        pb_field_bytes(9, encode_wire_text(systemvideo)),
    ])


def decode_c2g_login(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "username": _get_gb_str(f, 1),
        "password": _get_gb_str(f, 2),
        "verifycode": _get_gb_str(f, 3),
        "machinecode": _get_gb_str(f, 4),
        "sku": _get_gb_str(f, 5),
        "system": _get_int32(f, 6),
        "systemver": _get_gb_str(f, 7),
        "systemmaxmemory": _get_int32(f, 8),
        "systemvideo": _get_gb_str(f, 9),
    }


def encode_c2g_create_room(
    roomname: str,
    map_key: str,
    *,
    password: str = "",
    params: list[int] | None = None,
    gamemode: int = 0,
    mapmode: int = 0,
    roomtype: int = 0,
    ispublic: bool = True,
    ares: int = 0,
    sideonly: int = 0,
    host_ver: int = DEFAULT_PROTOCOL_VERSION_INT,
    exp_limit: int = 0,
    player_open: int = 8,
    delay: int = 12,
    oldstyle: int = 0,
) -> bytes:
    p = list(DEFAULT_PARAMS_29 if params is None else params)
    return b"".join([
        pb_field_bytes(1, encode_wire_text(roomname)),
        pb_field_bytes(2, encode_wire_text(password)),
        pb_field_bytes(3, encode_wire_text(map_key)),
        pb_field_packed_int32(4, p),
        pb_field_varint(5, gamemode),
        pb_field_varint(6, mapmode),
        pb_field_varint(7, roomtype),
        pb_field_bool(8, ispublic),
        pb_field_varint(9, ares),
        pb_field_varint(10, sideonly),
        pb_field_varint(11, host_ver),
        pb_field_varint(12, exp_limit),
        pb_field_varint(13, player_open),
        pb_field_varint(14, delay),
        pb_field_varint(15, oldstyle),
    ])


def decode_c2g_create_room(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "roomname": _get_gb_str(f, 1),
        "password": _get_gb_str(f, 2),
        "map": _get_gb_str(f, 3),
        "params": _get_repeated_int32(f, 4),
        "gamemode": _get_int32(f, 5),
        "mapmode": _get_int32(f, 6),
        "roomtype": _get_int32(f, 7),
        "ispublic": _get_bool(f, 8),
        "ares": _get_int32(f, 9),
        "sideonly": _get_int32(f, 10),
        "HostVer": _get_int32(f, 11),
        "expLimit": _get_int32(f, 12),
        "playerOpen": _get_int32(f, 13),
        "delay": _get_int32(f, 14),
        "oldstyle": _get_int32(f, 15),
    }


def encode_c2g_change_param(
    key: int,
    *,
    valint1: int = 0,
    valint2: int = 0,
    valstr: str | bytes = b"",
    is_public: bool = False,
    valint3: int = 0,
    valint4: int = 0,
    valstr2: str | bytes = b"",
    is_started: bool = False,
) -> bytes:
    return b"".join([
        pb_field_varint(1, key),
        pb_field_varint(2, valint1),
        pb_field_varint(3, valint2),
        pb_field_bytes(4, encode_wire_text(valstr)),
        pb_field_bool(5, is_public),
        pb_field_varint(6, valint3),
        pb_field_varint(7, valint4),
        pb_field_bytes(8, encode_wire_text(valstr2)),
        pb_field_bool(9, is_started),
    ])


def decode_c2g_change_param(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "key": _get_int32(f, 1),
        "valint1": _get_int32(f, 2),
        "valint2": _get_int32(f, 3),
        "valstr_bytes": _get_bytes(f, 4),
        "valstr": _get_gb_str(f, 4),
        "isPublic": _get_bool(f, 5),
        "valint3": _get_int32(f, 6),
        "valint4": _get_int32(f, 7),
        "valstr2_bytes": _get_bytes(f, 8),
        "valstr2": _get_gb_str(f, 8),
        "isStarted": _get_bool(f, 9),
    }


def encode_c2g_join_room(
    room_id: int,
    *,
    password: str = "",
    is_started: bool = False,
    is_public: bool = True,
    my_ver: int = DEFAULT_PROTOCOL_VERSION_INT,
    delay: int = 15,
    mystyle: int = 0,
) -> bytes:
    return b"".join([
        pb_field_varint(1, room_id),
        pb_field_bytes(2, encode_wire_text(password)),
        pb_field_bool(3, is_started),
        pb_field_bool(4, is_public),
        pb_field_varint(5, my_ver),
        pb_field_varint(6, delay),
        pb_field_varint(7, mystyle),
    ])


def decode_c2g_join_room(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "roomID": _get_int32(f, 1),
        "password": _get_gb_str(f, 2),
        "isStarted": _get_bool(f, 3),
        "isPublic": _get_bool(f, 4),
        "myVer": _get_int32(f, 5),
        "delay": _get_int32(f, 6),
        "mystyle": _get_int32(f, 7),
    }


def encode_c2g_notify_message(
    datatype: int,
    *,
    is_public: bool = False,
    is_started: bool = False,
) -> bytes:
    return b"".join([
        pb_field_varint(1, datatype),
        pb_field_bool(2, is_public),
        pb_field_bool(3, is_started),
    ])


def decode_c2g_notify_message(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "datatype": _get_int32(f, 1),
        "isPublic": _get_bool(f, 2),
        "isStarted": _get_bool(f, 3),
    }


def encode_c2g_status_changed(status: int, *, in_gaming: bool = False, roomid: int = 0) -> bytes:
    return b"".join([
        pb_field_varint(1, status),
        pb_field_bool(2, in_gaming),
        pb_field_varint(3, roomid),
    ])


def decode_c2g_status_changed(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "status": _get_int32(f, 1),
        "inGaming": _get_bool(f, 2),
        "roomid": _get_int32(f, 3),
    }


# --- Server -> Client Inner Messages ---

def encode_g2c_dynamic_data(d: dict) -> bytes:
    # Note: g2c_DynamicData string fields (1, 4, 5, 9) use UTF-8 in NetBag.proto!
    json_raw = d.get("JSON", b"")
    if isinstance(json_raw, str):
        json_raw = json_raw.encode("utf-8")
    return b"".join([
        pb_field_string(1, d.get("VoiceIP", "")),
        pb_field_varint(2, int(d.get("VoicePort", 0))),
        pb_field_varint(3, int(d.get("VoiceVer", 0))),
        pb_field_string(4, d.get("VoiceDownFile", "")),
        pb_field_string(5, d.get("DownHead", "")),
        pb_field_varint(6, int(d.get("DisableAutoSS", 0))),
        pb_field_varint(7, int(d.get("EnableFreeVIP", 0))),
        pb_field_varint(8, int(d.get("EnableADVIP", 0))),
        pb_field_string(9, d.get("GHDownFile", "")),
        pb_field_bytes(10, json_raw),
    ])


def decode_g2c_dynamic_data(raw: bytes) -> dict:
    if not raw:
        return {}
    f = pb_parse_fields(raw)
    return {
        "VoiceIP": _get_utf8(f, 1),
        "VoicePort": _get_int32(f, 2),
        "VoiceVer": _get_int32(f, 3),
        "VoiceDownFile": _get_utf8(f, 4),
        "DownHead": _get_utf8(f, 5),
        "DisableAutoSS": _get_int32(f, 6),
        "EnableFreeVIP": _get_int32(f, 7),
        "EnableADVIP": _get_int32(f, 8),
        "GHDownFile": _get_utf8(f, 9),
        "JSON": _get_bytes(f, 10),
    }


def encode_g2c_login_return(d: dict) -> bytes:
    dyn = encode_g2c_dynamic_data(d["DynamicData"]) if d.get("DynamicData") else b""
    return b"".join([
        pb_field_varint(1, int(d.get("loginres", 0))),
        pb_field_bytes(2, encode_wire_text(d.get("restext", ""))),
        pb_field_bytes(3, encode_wire_text(d.get("token", ""))),
        pb_field_varint(4, int(d.get("uid", 0))),
        pb_field_varint(5, int(d.get("vipexpire", 0))),
        pb_field_varint(6, int(d.get("svipexpire", 0))),
        pb_field_varint(7, int(d.get("experience", 0))),
        pb_field_bytes(8, encode_wire_text(d.get("nick", ""))),
        pb_field_varint(9, int(d.get("olduid", 0))),
        pb_field_varint(10, int(d.get("headimg", 0))),
        pb_field_varint(11, int(d.get("extratitle", 0))),
        pb_field_bytes(12, dyn),
        pb_field_varint(13, int(d.get("muteRemainMatch", 0))),
        pb_field_varint(14, int(d.get("muteRemainTime", 0))),
        pb_field_bytes(15, encode_wire_text(d.get("inRoomWarningReason", ""))),
    ])


def decode_g2c_login_return(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "loginres": _get_int32(f, 1),
        "restext": _get_gb_str(f, 2),
        "token_bytes": _get_bytes(f, 3),
        "token": _get_gb_str(f, 3),
        "uid": _get_int32(f, 4),
        "vipexpire": _get_int64(f, 5),
        "svipexpire": _get_int64(f, 6),
        "experience": _get_int32(f, 7),
        "nick": _get_gb_str(f, 8),
        "olduid": _get_int32(f, 9),
        "headimg": _get_int32(f, 10),
        "extratitle": _get_int32(f, 11),
        "DynamicData": decode_g2c_dynamic_data(_get_bytes(f, 12)),
        "muteRemainMatch": _get_int32(f, 13),
        "muteRemainTime": _get_int64(f, 14),
        "inRoomWarningReason": _get_gb_str(f, 15),
    }


def encode_g2c_generic_return(
    returncode: int,
    returntext: str = "",
    *,
    flag: int = 0,
    flagtext: str = "",
) -> bytes:
    return b"".join([
        pb_field_varint(1, returncode),
        pb_field_bytes(2, encode_wire_text(returntext)),
        pb_field_varint(3, flag),
        pb_field_bytes(4, encode_wire_text(flagtext)),
    ])


def decode_g2c_generic_return(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "returncode": _get_int32(f, 1),
        "returntext": _get_gb_str(f, 2),
        "flag": _get_int32(f, 3),
        "flagtext": _get_gb_str(f, 4),
    }


def encode_update_data(d: dict) -> bytes:
    files_bytes = []
    for fi in d.get("Files", []):
        fb = b"".join([
            pb_field_bytes(1, encode_wire_text(fi.get("Path", ""))),
            pb_field_varint(2, int(fi.get("CRC", 0)) & 0xFFFFFFFF),
            pb_field_bytes(3, encode_wire_text(fi.get("Down", ""))),
            pb_field_bool(4, bool(fi.get("IfExistThenUpdate", False))),
        ])
        files_bytes.append(pb_field_bytes(5, fb, emit_default=True))
    return b"".join([
        pb_field_varint(1, int(d.get("Version", DEFAULT_PROTOCOL_VERSION_INT))),
        pb_field_bytes(2, encode_wire_text(d.get("VerText", "1"))),
        pb_field_bytes(3, encode_wire_text(d.get("DownloadURL", ""))),
        pb_field_bytes(4, encode_wire_text(d.get("MapURL", ""))),
        *files_bytes,
        pb_field_bytes(6, encode_wire_text(d.get("MainexeDown", ""))),
    ])


def decode_update_data(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    files = []
    for fb in _get_repeated_bytes(f, 5):
        ff = pb_parse_fields(fb)
        files.append({
            "Path": _get_gb_str(ff, 1),
            "CRC": _get_uint32(ff, 2),
            "Down": _get_gb_str(ff, 3),
            "IfExistThenUpdate": _get_bool(ff, 4),
        })
    return {
        "Version": _get_int32(f, 1),
        "VerText": _get_gb_str(f, 2),
        "DownloadURL": _get_gb_str(f, 3),
        "MapURL": _get_gb_str(f, 4),
        "Files": files,
        "MainexeDown": _get_gb_str(f, 6),
    }


def encode_r2g_roomlist(rooms: list[dict], roomsvrid: int = 1, dtime: int = 0) -> bytes:
    parts = []
    for r in rooms:
        ri = b"".join([
            pb_field_varint(1, int(r.get("roomid", 0))),
            pb_field_bytes(2, encode_wire_text(r.get("roomname", ""))),
            pb_field_bytes(3, encode_wire_text(r.get("mapname", ""))),
            pb_field_varint(4, int(r.get("maptype", 0))),
            pb_field_varint(5, int(r.get("gamemode", 0))),
            pb_field_varint(6, int(r.get("roomtype", 0))),
            pb_field_varint(7, int(r.get("playersNum", 1))),
            pb_field_varint(8, int(r.get("maxPlayersNum", 8))),
            pb_field_varint(9, int(r.get("oldstyle", 0))),
            pb_field_varint(10, int(r.get("fakeroomid", 0))),
        ])
        parts.append(pb_field_bytes(1, ri, emit_default=True))
    parts.append(pb_field_varint(2, roomsvrid))
    parts.append(pb_field_varint(3, dtime))
    return b"".join(parts)


def decode_r2g_roomlist(raw: bytes) -> dict:
    raw = decompress_databytes_if_zlib(raw)
    f = pb_parse_fields(raw)
    rooms = []
    for rb in _get_repeated_bytes(f, 1):
        rf = pb_parse_fields(rb)
        rooms.append({
            "roomid": _get_int32(rf, 1),
            "roomname": _get_gb_str(rf, 2),
            "mapname": _get_gb_str(rf, 3),
            "maptype": _get_int32(rf, 4),
            "gamemode": _get_int32(rf, 5),
            "roomtype": _get_int32(rf, 6),
            "playersNum": _get_int32(rf, 7),
            "maxPlayersNum": _get_int32(rf, 8),
            "oldstyle": _get_int32(rf, 9),
            "fakeroomid": _get_int32(rf, 10),
        })
    return {
        "rooms": rooms,
        "roomsvrid": _get_int32(f, 2),
        "dtime": _get_int64(f, 3),
    }


def encode_r2g_roominfo(d: dict) -> bytes:
    player_chunks = []
    for p in d.get("players", []):
        pb = b"".join([
            pb_field_varint(1, int(p.get("uid", 0))),
            pb_field_bytes(2, encode_wire_text(p.get("nick", ""))),
            pb_field_varint(3, int(p.get("delay", 0))),
            pb_field_bytes(4, encode_wire_text(p.get("card", ""))),
            pb_field_varint(5, int(p.get("side", 0))),
            pb_field_varint(6, int(p.get("color", 0))),
            pb_field_varint(7, int(p.get("location", 0))),
            pb_field_varint(8, int(p.get("team", 0))),
            pb_field_varint(9, int(p.get("isready", 0))),
            pb_field_varint(10, int(p.get("isai", 0))),
            pb_field_varint(11, int(p.get("occupied", 0))),
            pb_field_varint(12, int(p.get("head", 0))),
            pb_field_varint(13, int(p.get("extratitle", 0))),
            pb_field_varint(14, int(p.get("extraint", 0))),
            pb_field_varint(15, int(p.get("headbadge", 0))),
            pb_field_bytes(16, encode_wire_text(p.get("warning", ""))),
            pb_field_packed_int32(17, [int(x) for x in p.get("recentGameID", [])]),
            pb_field_varint(18, int(p.get("ip", 0))),
            pb_field_varint(19, int(p.get("ouid", 0))),
            pb_field_bytes(20, encode_wire_text(p.get("acco", ""))),
        ])
        player_chunks.append(pb_field_bytes(10, pb, emit_default=True))
    return b"".join([
        pb_field_varint(1, int(d.get("roomid", 0))),
        pb_field_bytes(2, encode_wire_text(d.get("password", ""))),
        pb_field_bytes(3, encode_wire_text(d.get("roomname", ""))),
        pb_field_varint(4, int(d.get("gamemode", 0))),
        pb_field_varint(5, int(d.get("roomtype", 0))),
        pb_field_bytes(6, encode_wire_text(d.get("map", ""))),
        pb_field_bytes(7, encode_wire_text(d.get("mapname", ""))),
        pb_field_varint(8, int(d.get("maptype", 0))),
        pb_field_packed_int32(9, [int(x) for x in d.get("params", [])]),
        *player_chunks,
        pb_field_varint(11, int(d.get("datatype", 0))),
        pb_field_bool(12, bool(d.get("isInit", False))),
        pb_field_varint(13, int(d.get("mapmaxplayers", 8))),
        pb_field_bool(14, bool(d.get("isPublic", True))),
        pb_field_bool(15, bool(d.get("isStarted", False))),
        pb_field_bytes(16, encode_wire_text(d.get("announce", ""))),
        pb_field_varint(17, int(d.get("oldstyle", 0))),
        pb_field_varint(18, int(d.get("fakeroomid", 0))),
    ])


def decode_r2g_roominfo(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    players = []
    for pb in _get_repeated_bytes(f, 10):
        pf = pb_parse_fields(pb)
        players.append({
            "uid": _get_int32(pf, 1),
            "nick": _get_gb_str(pf, 2),
            "delay": _get_int32(pf, 3),
            "card": _get_gb_str(pf, 4),
            "side": _get_int32(pf, 5),
            "color": _get_int32(pf, 6),
            "location": _get_int32(pf, 7),
            "team": _get_int32(pf, 8),
            "isready": _get_int32(pf, 9),
            "isai": _get_int32(pf, 10),
            "occupied": _get_int32(pf, 11),
            "head": _get_int32(pf, 12),
            "extratitle": _get_int32(pf, 13),
            "extraint": _get_int32(pf, 14),
            "headbadge": _get_int32(pf, 15),
            "warning": _get_gb_str(pf, 16),
            "recentGameID": _get_repeated_int32(pf, 17),
            "ip": _get_int32(pf, 18),
            "ouid": _get_int32(pf, 19),
            "acco": _get_gb_str(pf, 20),
        })
    return {
        "roomid": _get_int32(f, 1),
        "password": _get_gb_str(f, 2),
        "has_password": (2 in f),
        "roomname": _get_gb_str(f, 3),
        "gamemode": _get_int32(f, 4),
        "roomtype": _get_int32(f, 5),
        "map": _get_gb_str(f, 6),
        "mapname": _get_gb_str(f, 7),
        "maptype": _get_int32(f, 8),
        "params": _get_repeated_int32(f, 9),
        "players": players,
        "datatype": _get_int32(f, 11),
        "isInit": _get_bool(f, 12),
        "mapmaxplayers": _get_int32(f, 13),
        "isPublic": _get_bool(f, 14),
        "has_isPublic": (14 in f),
        "isStarted": _get_bool(f, 15),
        "announce": _get_gb_str(f, 16),
        "has_announce": (16 in f),
        "oldstyle": _get_int32(f, 17),
        "fakeroomid": _get_int32(f, 18),
    }


def apply_r2g_roominfo_delta(cached_room: dict | None, incoming: dict) -> dict:
    """Reference _302RoomInfo incremental state reducer (@ 0x52a940 -> 0x51d008..0x51d2a4).

    - datatype == 20 (or cached_room is None): full 8-slot snapshot replacement.
      On isInit == False refreshes, preserves cached isPublic and announce when omitted on wire.
    - datatype in 0..7: single-slot update; incoming['players'][0] replaces cached['players'][datatype].
    - datatype == 21: params-only update; incoming['params'] replaces cached['params'].
    - datatype == 22: map/mode-only update; incoming['map'/'mapname'/'maptype'/'gamemode'] updates cached.
    """
    dt = int(incoming.get("datatype", ROOM_INFO_DATATYPE_FULL))
    is_init = bool(incoming.get("isInit", False))
    if cached_room is None or dt == ROOM_INFO_DATATYPE_FULL or is_init:
        merged = dict(incoming)
        merged["params"] = list(incoming.get("params", []))
        merged["players"] = [dict(p) for p in incoming.get("players", [])]
        if cached_room is not None and not is_init:
            if not incoming.get("has_isPublic", False) and not incoming.get("isPublic", False):
                merged["isPublic"] = bool(cached_room.get("isPublic", False))
            if not incoming.get("has_announce", False) and not incoming.get("announce", ""):
                merged["announce"] = str(cached_room.get("announce", ""))
            if not incoming.get("has_password", False) and not incoming.get("password", ""):
                merged["password"] = str(cached_room.get("password", ""))
        return merged

    merged = dict(cached_room)
    merged["params"] = list(cached_room.get("params", []))
    merged["players"] = [dict(p) for p in cached_room.get("players", [])]
    if int(incoming.get("fakeroomid", 0)) != 0:
        merged["fakeroomid"] = int(incoming["fakeroomid"])

    if ROOM_INFO_DATATYPE_SLOT_MIN <= dt <= ROOM_INFO_DATATYPE_SLOT_MAX:
        inc_players = incoming.get("players", [])
        if inc_players and dt < len(merged["players"]):
            merged["players"][dt] = dict(inc_players[0])
    elif dt == ROOM_INFO_DATATYPE_PARAMS_ONLY:
        if incoming.get("params"):
            merged["params"] = list(incoming["params"])
    elif dt == ROOM_INFO_DATATYPE_MAP_ONLY:
        if incoming.get("map"):
            merged["map"] = incoming["map"]
        if incoming.get("mapname"):
            merged["mapname"] = incoming["mapname"]
        merged["maptype"] = int(incoming.get("maptype", merged.get("maptype", 0)))
        merged["gamemode"] = int(incoming.get("gamemode", merged.get("gamemode", 0)))
    return merged


def parse_room_chat_event(evt: dict) -> dict:
    """Decode mtype=303 eventid=16 into {senderNickname, text, senderUid, isSystem} (@ 0x52b289 -> 0x51c6c0)."""
    sender_nick = str(evt.get("eventtext2", "") or "")
    raw_body = str(evt.get("eventtext", "") or "")
    if sender_nick and raw_body.startswith(f"{sender_nick}:"):
        raw_body = raw_body[len(sender_nick) + 1 :]
    return {
        "senderNickname": sender_nick,
        "text": raw_body,
        "senderUid": int(evt.get("eventint", 0) or 0),
        "isSystem": (not sender_nick),
    }


def encode_r2g_roomevent(
    eventid: int,
    *,
    eventtext: str = "",
    eventint: int = 0,
    eventtext2: str = "",
    eventint2: bytes | str = b"",
    eventint3: int = 0,
    eventint4: int = 0,
    eventlong1: int = 0,
    eventlong2: int = 0,
    eventtext3: str = "",
) -> bytes:
    return b"".join([
        pb_field_varint(1, eventid),
        pb_field_bytes(2, encode_wire_text(eventtext)),
        pb_field_varint(3, eventint),
        pb_field_bytes(4, encode_wire_text(eventtext2)),
        pb_field_bytes(5, encode_wire_text(eventint2)),
        pb_field_varint(6, eventint3),
        pb_field_varint(7, eventint4),
        pb_field_varint(8, eventlong1),
        pb_field_varint(9, eventlong2),
        pb_field_bytes(10, encode_wire_text(eventtext3)),
    ])


def decode_r2g_roomevent(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    return {
        "eventid": _get_int32(f, 1),
        "eventtext": _get_gb_str(f, 2),
        "eventint": _get_int32(f, 3),
        "eventtext2": _get_gb_str(f, 4),
        "eventint2": _get_gb_str(f, 5),
        "eventint3": _get_int32(f, 6),
        "eventint4": _get_int32(f, 7),
        "eventlong1": _get_int64(f, 8),
        "eventlong2": _get_int64(f, 9),
        "eventtext3": _get_gb_str(f, 10),
    }


def encode_r2g_gamestart(d: dict) -> bytes:
    p_chunks = []
    for p in d.get("Players", []):
        pb = b"".join([
            pb_field_bytes(1, encode_wire_text(p.get("Nick", ""))),
            pb_field_varint(2, int(p.get("Side", 0))),
            pb_field_varint(3, int(p.get("Color", 0))),
            pb_field_varint(4, int(p.get("Location", 0))),
            pb_field_varint(5, int(p.get("Team", 0))),
            pb_field_varint(6, int(p.get("isai", 0))),
            pb_field_varint(7, int(p.get("Port", 0))),
            pb_field_varint(8, int(p.get("UID", 0))),
            pb_field_varint(9, int(p.get("ouid", 0))),
            pb_field_bytes(10, encode_wire_text(p.get("acco", ""))),
        ])
        p_chunks.append(pb_field_bytes(7, pb, emit_default=True))
    return b"".join([
        pb_field_bytes(1, encode_wire_text(d.get("map", ""))),
        pb_field_varint(2, int(d.get("Seed", 0))),
        pb_field_varint(3, int(d.get("GameMode", 0))),
        pb_field_varint(4, int(d.get("MapMode", 0))),
        pb_field_bytes(5, encode_wire_text(d.get("Tunnel", ""))),
        pb_field_packed_int32(6, [int(x) for x in d.get("params", [])]),
        *p_chunks,
        pb_field_varint(8, int(d.get("PlayerCount", 0))),
        pb_field_varint(9, int(d.get("AIPlayers", 0))),
        pb_field_varint(10, int(d.get("TunnelPort", 0))),
        pb_field_varint(11, int(d.get("Ares", 0))),
        pb_field_bool(12, bool(d.get("isSinglePlayer", False))),
        pb_field_varint(13, int(d.get("gameID", 0))),
        pb_field_varint(14, int(d.get("oldstyle", 0))),
    ])


def decode_r2g_gamestart(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    players = []
    for pb in _get_repeated_bytes(f, 7):
        pf = pb_parse_fields(pb)
        players.append({
            "Nick": _get_gb_str(pf, 1),
            "Side": _get_int32(pf, 2),
            "Color": _get_int32(pf, 3),
            "Location": _get_int32(pf, 4),
            "Team": _get_int32(pf, 5),
            "isai": _get_int32(pf, 6),
            "Port": _get_int32(pf, 7),
            "UID": _get_int32(pf, 8),
            "ouid": _get_int32(pf, 9),
            "acco": _get_gb_str(pf, 10),
        })
    return {
        "map": _get_gb_str(f, 1),
        "Seed": _get_int32(f, 2),
        "GameMode": _get_int32(f, 3),
        "MapMode": _get_int32(f, 4),
        "Tunnel": _get_gb_str(f, 5),
        "params": _get_repeated_int32(f, 6),
        "Players": players,
        "PlayerCount": _get_int32(f, 8),
        "AIPlayers": _get_int32(f, 9),
        "TunnelPort": _get_int32(f, 10),
        "Ares": _get_int32(f, 11),
        "isSinglePlayer": _get_bool(f, 12),
        "gameID": _get_int32(f, 13),
        "oldstyle": _get_int32(f, 14),
    }


def encode_g2c_friend_lists(friends: list[dict], msg_type: int) -> bytes:
    f_chunks = []
    for fr in friends:
        c_chunks = []
        for ch in fr.get("chats", []):
            cb = b"".join([
                pb_field_varint(1, int(ch.get("senddate", 0))),
                pb_field_bytes(2, encode_wire_text(ch.get("chatdata", ""))),
            ])
            c_chunks.append(pb_field_bytes(7, cb, emit_default=True))
        fb = b"".join([
            pb_field_varint(1, int(fr.get("uid", 0))),
            pb_field_bytes(2, encode_wire_text(fr.get("nick", ""))),
            pb_field_bytes(3, encode_wire_text(fr.get("remark", ""))),
            pb_field_varint(4, int(fr.get("headimg", 0))),
            pb_field_varint(5, int(fr.get("status", PRESENCE_OFFLINE))),
            pb_field_varint(6, int(fr.get("lastlogin", 0))),
            *c_chunks,
            pb_field_varint(8, int(fr.get("roomid", 0))),
            pb_field_varint(9, int(fr.get("ExtraTitle", 0))),
            pb_field_bytes(10, encode_wire_text(fr.get("gatesid", ""))),
        ])
        f_chunks.append(pb_field_bytes(1, fb, emit_default=True))
    f_chunks.append(pb_field_varint(2, msg_type))
    return b"".join(f_chunks)


def decode_g2c_friend_lists(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    friends = []
    for fb in _get_repeated_bytes(f, 1):
        ff = pb_parse_fields(fb)
        chats = []
        for cb in _get_repeated_bytes(ff, 7):
            cf = pb_parse_fields(cb)
            chats.append({
                "senddate": _get_int64(cf, 1),
                "chatdata": _get_gb_str(cf, 2),
            })
        friends.append({
            "uid": _get_int32(ff, 1),
            "nick": _get_gb_str(ff, 2),
            "remark": _get_gb_str(ff, 3),
            "headimg": _get_int32(ff, 4),
            "status": _get_int32(ff, 5),
            "lastlogin": _get_int64(ff, 6),
            "chats": chats,
            "roomid": _get_int32(ff, 8),
            "ExtraTitle": _get_int32(ff, 9),
            "gatesid": _get_gb_str(ff, 10),
        })
    return {
        "Friends": friends,
        "MSGType": _get_int32(f, 2),
    }


def format_friend_room_invite_remark(
    map_name: str, is_public: bool, is_started: bool = False
) -> str:
    """Build live MSGType=6 FriendsInfo.remark '<mapName><isPublic:0|1><isStarted:0|1>' (@ 0x52f46b -> 0x50d918)."""
    pub_ch = "1" if bool(is_public) else "0"
    started_ch = "1" if bool(is_started) else "0"
    return f"{map_name or ''}{pub_ch}{started_ch}"


def parse_friend_room_invite(friend_info: dict) -> dict:
    """Decode MSGType=6 FriendsInfo matching OnFriendInvited (0x52f3e4) & AddInvite (0x50d918..0x50d975).

    - remark (tag 3): '<mapName><isPublic:0|1><isStarted:0|1>'
    - chats[0].chatdata (tag 7 -> tag 2): plaintext room password (never mapName or JSON!)
    - roomid (tag 8): target internal roomid
    """
    raw_remark = str(friend_info.get("remark", "") or "")
    if (
        len(raw_remark) >= 2
        and raw_remark[-2] in ("0", "1")
        and raw_remark[-1] in ("0", "1")
    ):
        map_name = raw_remark[:-2]
        is_public = raw_remark[-2] == "1"
        is_started = raw_remark[-1] == "1"
    else:
        map_name = raw_remark
        is_public = True
        is_started = False
    chats = friend_info.get("chats") or []
    password = str(chats[-1].get("chatdata", "") or "") if chats else ""
    return {
        "uid": int(friend_info.get("uid", 0) or 0),
        "nick": str(friend_info.get("nick", "") or ""),
        "roomid": int(friend_info.get("roomid", 0) or 0),
        "mapName": map_name,
        "isPublic": is_public,
        "isStarted": is_started,
        "password": password,
    }


def encode_g2c_black_lists(black_users: list[dict], msg_type: int = 1) -> bytes:
    chunks = []
    for bu in black_users:
        bb = b"".join([
            pb_field_varint(1, int(bu.get("uid", 0))),
            pb_field_bytes(2, encode_wire_text(bu.get("nick", ""))),
        ])
        chunks.append(pb_field_bytes(1, bb, emit_default=True))
    chunks.append(pb_field_varint(2, msg_type))
    return b"".join(chunks)


def decode_g2c_black_lists(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    users = []
    for bb in _get_repeated_bytes(f, 1):
        bf = pb_parse_fields(bb)
        users.append({
            "uid": _get_int32(bf, 1),
            "nick": _get_gb_str(bf, 2),
        })
    return {"BlackUsers": users, "MSGType": _get_int32(f, 2)}


def encode_g2c_map_data(map_lists: list[dict], msg_type: int = 1) -> bytes:
    chunks = [pb_field_varint(1, msg_type)]
    for mi in map_lists:
        mb = b"".join([
            pb_field_bytes(1, encode_wire_text(mi.get("mapName", ""))),
            pb_field_bytes(2, encode_wire_text(mi.get("mapFile", ""))),
            pb_field_varint(3, int(mi.get("rid", 0))),
        ])
        chunks.append(pb_field_bytes(2, mb, emit_default=True))
    return b"".join(chunks)


def decode_g2c_map_data(raw: bytes) -> dict:
    f = pb_parse_fields(raw)
    maps = []
    for mb in _get_repeated_bytes(f, 2):
        mf = pb_parse_fields(mb)
        maps.append({
            "mapName": _get_gb_str(mf, 1),
            "mapFile": _get_gb_str(mf, 2),
            "rid": _get_int32(mf, 3),
        })
    return {"MSGType": _get_int32(f, 1), "MapLists": maps}


# ---------------------------------------------------------------------------
# 3. Perspective-Rotated spawn.ini Synthesis & .ra2mp Package Builder
# ---------------------------------------------------------------------------

def convert_ipv4_to_binkw64_int32(dotted_ip: str) -> int:
    """Replicate Windows HTEsport.Client ConvertIpToInt (@ 0x5298c4): big-endian signed int32."""
    octets = [int(p) for p in dotted_ip.strip().split(".")]
    if len(octets) != 4 or any(o < 0 or o > 255 for o in octets):
        raise ValueError(f"Invalid IPv4 address: {dotted_ip}")
    raw_reversed = bytes(reversed(octets))
    return struct.unpack("<i", raw_reversed)[0]


def _is_gamestart_human_entry(p: dict) -> bool:
    """Return True iff r2g_gameStart.playerinfo represents a Human house (@ 0x52995a: isai == -1 or UID > 0)."""
    uid = int(p.get("UID", 0))
    is_ai = int(p.get("isai", SLOT_ISAI_HUMAN_OR_NONE))
    return uid > 0 or is_ai < 0


def _is_gamestart_ai_entry(p: dict) -> bool:
    """Return True iff r2g_gameStart.playerinfo represents an AI house (UID==0 and isai in 0..2)."""
    uid = int(p.get("UID", 0))
    is_ai = int(p.get("isai", SLOT_ISAI_HUMAN_OR_NONE))
    return uid == 0 and (SLOT_ISAI_HARD <= is_ai <= SLOT_ISAI_EASY)


def resolve_ht_makemap_mode(game_start: dict) -> int:
    """Resolve authoritative 1..12 scenario ruleset mode from r2g_gameStart.MapMode (tag 4) (@ 0x5243fe -> 0x528c0f)."""
    mm = int(game_start.get("MapMode", 0) or 0)
    return mm if mm > 0 else 1


def normalize_ht_virtual_port(raw_port: int | None, default_port: int = 28581) -> int:
    """Normalize 16-bit virtual tunnel port (handling negative signed-Int16 wire sign-extension)."""
    if raw_port is None:
        return int(default_port) & 0xFFFF
    val = int(raw_port)
    if val == 0:
        return int(default_port) & 0xFFFF
    return val & 0xFFFF


def to_signed_int16_wire_port(port: int) -> int:
    """Replicate live HTPlatform _305GameStart Int16 -> Int32 sign-extension for ports >= 32768."""
    u16 = int(port) & 0xFFFF
    return (u16 - 0x10000) if u16 >= 0x8000 else u16


def is_ht_room_unsupported_mod(room_or_gamestart: dict) -> bool:
    """Unified mod guard across _304RoomList, _302RoomInfo, and _305GameStart (Ares != 0 or GameMode == 4)."""
    ares = int(room_or_gamestart.get("Ares", room_or_gamestart.get("ares", 0)) or 0)
    gm = int(room_or_gamestart.get("GameMode", room_or_gamestart.get("gamemode", 0)) or 0)
    return ares != 0 or gm == HT_ENGINE_MODE_GONGHUI


def synthesize_ht_spawn_ini(
    game_start: dict,
    local_uid: int,
    *,
    platform: str = "ipad",
) -> str:
    """Synthesize deterministic spawn.ini from r2g_gameStart per Section 3.6 & MakeSpawn (@ 0x528fa0)."""
    ares = int(game_start.get("Ares", 0))
    raw_engine_mode = int(game_start.get("GameMode", 0))
    engine_game_mode = raw_engine_mode if raw_engine_mode > 0 else HT_ENGINE_MODE_YR
    if ares != 0 or engine_game_mode == HT_ENGINE_MODE_GONGHUI:
        raise ValueError("Unsupported DLL mod (Ares or GongHui) for native iPadOS YR 1.001 engine")

    players = list(game_start.get("Players", []))
    raw_humans = [(idx, p) for idx, p in enumerate(players) if _is_gamestart_human_entry(p)]
    raw_ais = [(idx, p) for idx, p in enumerate(players) if _is_gamestart_ai_entry(p)]

    # Proto3 default-slot guard (@ 0x529051..0x5290fc): r2g_gameStart.playerinfo has no 'occupied' field
    # and isai=0 (Hard AI) matches proto3's omitted int32 default (0). Enforce authoritative PlayerCount
    # (tag 8) and AIPlayers (tag 9) bounds whenever trailing unused default entries exist in Players.
    declared_humans = int(game_start.get("PlayerCount", 0))
    if declared_humans > 0 and len(raw_humans) > declared_humans:
        raw_humans = raw_humans[:declared_humans]
    if "AIPlayers" in game_start:
        declared_ais = max(0, int(game_start.get("AIPlayers", 0)))
        if (len(raw_humans) + declared_ais) < len(players) and len(raw_ais) > declared_ais:
            raw_ais = raw_ais[:declared_ais]

    if len(raw_humans) + len(raw_ais) > 8:
        raise ValueError("r2g_gameStart.Players cannot exceed 8 total active slots")

    local_idx = -1
    for idx, p in raw_humans:
        if int(p.get("UID", 0)) == local_uid:
            local_idx = idx
            break
    if local_idx < 0:
        raise ValueError(f"Local UID {local_uid} not found in r2g_gameStart.Players")

    local_p = players[local_idx]
    params = list(game_start.get("params", []))
    while len(params) < 29:
        params.append(DEFAULT_PARAMS_29[len(params)])

    def yn(flag: int) -> str:
        # MakeSpawn @ 0x52972c..0x52974a: enabled iff value is 1 (on) or 3 (locked on); 2 = locked off!
        return "Yes" if int(flag) in (1, 3) else "No"

    active_entries = [*raw_humans, *raw_ais]
    reserved_ai_colors = {int(p.get("Color", -1)) for _, p in raw_ais if 0 <= int(p.get("Color", -1)) <= 7}
    used_human_colors: set[int] = set()
    resolved_color_by_slot: dict[int, int] = {}
    for idx, p in raw_humans:
        c_raw = int(p.get("Color", -1))
        if 0 <= c_raw <= 7 and c_raw not in used_human_colors:
            c_val = c_raw
        else:
            preferred = [c for c in range(8) if c not in used_human_colors and c not in reserved_ai_colors]
            fallback = [c for c in range(8) if c not in used_human_colors]
            c_val = preferred[0] if preferred else fallback[0]
        used_human_colors.add(c_val)
        resolved_color_by_slot[idx] = c_val

    seen_locs: set[int] = set()
    for idx, p in active_entries:
        is_spec = _is_gamestart_human_entry(p) and int(p.get("Side", 0)) == SIDE_SPECTATOR
        loc = int(p.get("Location", LOCATION_RANDOM))
        if is_spec or loc < 0 or loc == LOCATION_RANDOM:
            continue
        if loc > 7:
            raise ValueError(f"Invalid spawn Location {loc} (expected 0..7, 20, or negative for random)")
        if loc in seen_locs:
            raise ValueError(f"Duplicate fixed spawn Location {loc} in r2g_gameStart.Players")
        seen_locs.add(loc)

    humans = [p for _, p in raw_humans]
    ais = [p for _, p in raw_ais]
    is_single = bool(game_start.get("isSinglePlayer", False)) or len(humans) <= 1
    local_color = resolved_color_by_slot[local_idx]
    local_raw_side = int(local_p.get("Side", 0))
    local_is_spec = (local_raw_side == SIDE_SPECTATOR)

    spawn_game_mode = resolve_ht_makemap_mode(game_start)
    resolved_local_uid = int(local_p.get("UID", local_uid))
    fix_or_ast = "True" if int(params[17]) == 1 else "False"

    lines = [
        "[Settings]",
        f"Name={local_p.get('Nick', 'Player')}",
        "Scenario=mp.dat",
        f"Side={0 if local_is_spec else local_raw_side}",
        f"IsSpectator={'True' if local_is_spec else 'False'}",
        f"Color={local_color}",
        "CustomLoadScreen=",
        f"AIPlayers={len(ais)}",
        f"PlayerCount={len(humans)}",
        f"Seed={int(game_start.get('Seed', 12345))}",
        f"Ra2Mode={'Yes' if engine_game_mode == HT_ENGINE_MODE_RA2_CLASSIC else 'No'}",
        f"GameMode={spawn_game_mode}",
        "Bases=Yes",
        "FogOfWar=No",
        "SidebarHack=Yes",
        "AttackNeutralUnits=Yes",
        "ConnTimeout=600",
        "ReconnectTimeout=400",
        f"disable_reconn={'True' if int(params[12]) == 1 else 'False'}",
        "clicks=10",
        f"quick_match={'True' if int(params[21]) == 1 else 'False'}",
        f"fix_bug={fix_or_ast}",
        f"AST={fix_or_ast}",
        f"UU={resolved_local_uid}",
        "block_t=false",
    ]
    # Verified in MakeSpawn (0x52944a..0x529490) and gamemd-spawn.exe (0x00b7d353..0x00b7d473):
    # Protocol=1 is written ONLY for multiplayer (!isSinglePlayer) when params[23] == 1.
    if not is_single and int(params[23]) == 1:
        lines.append("Protocol=1")
    lines.extend([
        f"DisableChat={'True' if int(params[14]) == 1 else 'False'}",
        f"ShortGame={yn(params[0])}",
        f"Crates={yn(params[1])}",
        f"BuildOffAlly={yn(params[2])}",
        f"Superweapons={yn(params[3])}",
        f"MCVRedeploy={yn(params[5])}",
        f"MultiEngineer={yn(params[6])}",
        f"BridgeDestroy={yn(params[7])}",
        f"AlliesAllowed={yn(params[8])}",
        f"ally_repair={'true' if int(params[25]) == 1 else 'false'}",
        f"UnitCount={int(params[26])}",
        f"Credits={int(params[27])}",
        f"GameSpeed={int(params[28])}",
        f"Port={normalize_ht_virtual_port(local_p.get('Port', 0), 28581)}",
        f"GameID={int(game_start.get('gameID', 1))}",
        f"game_version={1 if int(params[24]) == 1 else 0}",
        "",
    ])

    tunnel_ip = str(game_start.get("Tunnel", "")).strip()
    tunnel_port = int(game_start.get("TunnelPort", 0))
    if not is_single and tunnel_ip and tunnel_port > 0:
        formatted_ip = (
            str(convert_ipv4_to_binkw64_int32(tunnel_ip))
            if platform.lower().startswith("win")
            else tunnel_ip
        )
        lines.extend([
            "[Tunnel]",
            f"Ip={formatted_ip}",
            f"Port={tunnel_port}",
            "",
        ])

    other_num = 1
    for idx, peer in raw_humans:
        if idx == local_idx:
            continue
        peer_raw_side = int(peer.get("Side", 0))
        peer_is_spec = (peer_raw_side == SIDE_SPECTATOR)
        lines.extend([
            f"[Other{other_num}]",
            f"Name={peer.get('Nick', f'Peer{other_num}')}",
            f"Side={0 if peer_is_spec else peer_raw_side}",
            f"IsSpectator={'True' if peer_is_spec else 'False'}",
            f"Color={resolved_color_by_slot[idx]}",
            "Ip=0.0.0.0",
            f"Port={normalize_ht_virtual_port(peer.get('Port', 0), 28581 + other_num)}",
            "",
        ])
        other_num += 1

    # Global perspective-independent house ordering matching gamemd-spawn.exe Assign_Houses (0x00687f10):
    # Multi1..Multi{nHumans} = all human players sorted strictly by resolved Color ascending (0..7);
    # Multi{nHumans+1}..Multi{nHumans+nAIs} = all AI players in Players array order.
    ordered_humans = sorted(raw_humans, key=lambda item: resolved_color_by_slot[item[0]])
    ordered_houses = [*ordered_humans, *raw_ais]

    spawn_locs: list[str] = []
    spectators: list[str] = []
    handicaps: list[str] = []
    countries: list[str] = []
    colors: list[str] = []
    team_by_multi: dict[int, int] = {}

    for house_order, (orig_slot, p) in enumerate(ordered_houses):
        multi_idx = house_order + 1
        is_ai_entry = _is_gamestart_ai_entry(p)
        is_spec = (not is_ai_entry) and int(p.get("Side", 0)) == SIDE_SPECTATOR
        if is_spec:
            spectators.append(f"Multi{multi_idx}=Yes")
        loc = int(p.get("Location", LOCATION_RANDOM))
        if 0 <= loc <= 7 and not is_spec:
            spawn_locs.append(f"Multi{multi_idx}={loc}")
        if is_ai_entry:
            # HTPlatform AI (@ 0x529b1c): isai 0=Hard(0), 1=Normal(1), 2=Easy(2) written directly!
            handicap = max(0, min(2, int(p.get("isai", SLOT_ISAI_NORMAL))))
            handicaps.append(f"Multi{multi_idx}={handicap}")
            countries.append(f"Multi{multi_idx}={max(0, min(9, int(p.get('Side', 0))))}")
            ai_col = int(p.get("Color", orig_slot % 8))
            colors.append(f"Multi{multi_idx}={max(0, min(7, ai_col))}")
        team = int(p.get("Team", 0))
        if team > 0 and not is_spec:
            team_by_multi[multi_idx] = team

    if spectators:
        lines.extend(["[IsSpectator]", *spectators, ""])
    if spawn_locs:
        lines.extend(["[SpawnLocations]", *spawn_locs, ""])
    if handicaps:
        lines.extend(["[HouseHandicaps]", *handicaps, ""])
    if countries:
        lines.extend(["[HouseCountries]", *countries, ""])
    if colors:
        lines.extend(["[HouseColors]", *colors, ""])

    ally_names = [
        "HouseAllyOne", "HouseAllyTwo", "HouseAllyThree", "HouseAllyFour",
        "HouseAllyFive", "HouseAllySix", "HouseAllySeven",
    ]
    for m_idx, team in sorted(team_by_multi.items()):
        allies = [other - 1 for other, oteam in sorted(team_by_multi.items()) if other != m_idx and oteam == team]
        if allies:
            lines.append(f"[Multi{m_idx}_Alliances]")
            for k, house_zero_based in enumerate(allies[:7]):
                lines.append(f"{ally_names[k]}={house_zero_based}")
            lines.append("")

    return "\r\n".join(lines).rstrip() + "\r\n"


def build_synthetic_map_bytes(title: str, max_players: int = 8) -> tuple[str, bytes]:
    """Create a deterministic valid RA2/YR INI map payload and its 40-char SHA-1."""
    content = (
        "[Basic]\r\n"
        f"Name={title}\r\n"
        "MultiplayerOnly=1\r\n"
        f"MaxPlayer={max_players}\r\n"
        "Official=yes\r\n"
        "\r\n"
        "[Map]\r\n"
        "Theater=TEMPERATE\r\n"
        "Size=0,0,60,60\r\n"
        "LocalSize=2,4,56,52\r\n"
        "\r\n"
        "[Header]\r\n"
        "Width=60\r\n"
        "Height=60\r\n"
        "StartX=2\r\n"
        "StartY=4\r\n"
        f"NumberStartingPoints={max_players}\r\n"
        "\r\n"
        "[Waypoints]\r\n"
        + "".join(f"{i}={1000 + i * 101}\r\n" for i in range(max_players))
        + "\r\n"
        "[IsoMapPack5]\r\n"
        "1=AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHHIIIIJJJJKKKKLLLLMMMMNNNNOOOOPPPP\r\n"
    ).encode("utf-8")
    sha1_hex = hashlib.sha1(content).hexdigest()
    return sha1_hex, content


# Pure-Python FIPS 46-3 64-bit DES-ECB tables matching HTEsport.Client.exe (0x522810..0x522db7)
_DES_IP = (
    58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
)
_DES_FP = (
    40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
    38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
    36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
    34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
)
_DES_E = (
    32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9,
    8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
    16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25,
    24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
)
_DES_P = (
    16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
    2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
)
_DES_PC1 = (
    57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18,
    10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
    14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
)
_DES_PC2 = (
    14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10,
    23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
    41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
    44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
)
_DES_SHIFTS = (1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1)
_DES_SBOXES = (
    (
        14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
        0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
        4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
        15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
    ),
    (
        15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
        3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
        0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
        13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
    ),
    (
        10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
        13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
        13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
        1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
    ),
    (
        7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
        13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
        10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
        3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
    ),
    (
        2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
        14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
        4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
        11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
    ),
    (
        12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
        10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
        9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
        4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
    ),
    (
        4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
        13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
        1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
        6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
    ),
    (
        13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
        1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
        7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
        2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
    ),
)


def _des_perm(val: int, in_bits: int, table: tuple[int, ...]) -> int:
    out = 0
    for pos in table:
        out = (out << 1) | ((val >> (in_bits - pos)) & 1)
    return out


def _des_subkeys(key8: bytes) -> list[int]:
    k64 = struct.unpack(">Q", key8)[0]
    k56 = _des_perm(k64, 64, _DES_PC1)
    c = (k56 >> 28) & 0x0FFFFFFF
    d = k56 & 0x0FFFFFFF
    subkeys: list[int] = []
    for sh in _DES_SHIFTS:
        c = ((c << sh) | (c >> (28 - sh))) & 0x0FFFFFFF
        d = ((d << sh) | (d >> (28 - sh))) & 0x0FFFFFFF
        subkeys.append(_des_perm((c << 28) | d, 56, _DES_PC2))
    return subkeys


def des_ecb_crypt(data: bytes, key8: bytes, *, decrypt: bool = False) -> bytes:
    """Pure-Python 64-bit DES-ECB (CipherMode.ECB, PaddingMode.Zeros) per 0x522a7c/0x522b38."""
    if len(key8) != 8:
        raise ValueError(f"DES key must be 8 bytes, got {len(key8)}")
    if len(data) % 8 != 0:
        if decrypt:
            raise ValueError(f"DES ciphertext length {len(data)} is not a multiple of 8")
        data = data + (b"\x00" * (8 - (len(data) % 8)))
    subkeys = _des_subkeys(key8)
    if decrypt:
        subkeys = list(reversed(subkeys))
    out = bytearray(len(data))
    for off in range(0, len(data), 8):
        blk = _des_perm(struct.unpack_from(">Q", data, off)[0], 64, _DES_IP)
        left = (blk >> 32) & 0xFFFFFFFF
        right = blk & 0xFFFFFFFF
        for sk in subkeys:
            exp = _des_perm(right, 32, _DES_E) ^ sk
            s_out = 0
            for s_idx in range(8):
                chunk = (exp >> (42 - 6 * s_idx)) & 0x3F
                row = ((chunk & 0x20) >> 4) | (chunk & 0x01)
                col = (chunk >> 1) & 0x0F
                s_out = (s_out << 4) | _DES_SBOXES[s_idx][(row << 4) | col]
            left, right = right, left ^ _des_perm(s_out, 32, _DES_P)
        struct.pack_into(">Q", out, off, _des_perm((right << 32) | left, 64, _DES_FP))
    return bytes(out)


def derive_ra2mp_des_key(password: str = RA2MP_PASSWORD) -> bytes:
    """Derive 8-byte DES key via 8-byte XOR fold + per-byte bit reversal (@ 0x522a20 & 0x522860)."""
    acc = [0] * 8
    for idx, b in enumerate(password.encode("latin-1")):
        acc[idx % 8] ^= b
    return bytes(int(f"{byte_val:08b}"[::-1], 2) for byte_val in acc)


def derive_ra2mp_key(password: str = RA2MP_PASSWORD) -> bytes:
    """Alias for derive_ra2mp_des_key returning the 8-byte DES-ECB key."""
    return derive_ra2mp_des_key(password)


def ra2mp_des_encrypt_payload(payload: bytes, password: str = RA2MP_PASSWORD) -> bytes:
    """Encrypt 1.txt payload with [uint32_le length] prefix + ZeroPadding DES-ECB (@ 0x522c58)."""
    framed = struct.pack("<I", len(payload)) + payload
    rem = len(framed) % 8
    if rem:
        framed += b"\x00" * (8 - rem)
    return des_ecb_crypt(framed, derive_ra2mp_des_key(password), decrypt=False)


def ra2mp_des_decrypt_payload(ciphertext: bytes, password: str = RA2MP_PASSWORD) -> bytes:
    """Decrypt 1.txt DES-ECB payload and slice [4 : 4 + uint32_le_len] (@ 0x522bf4)."""
    if len(ciphertext) < 8 or (len(ciphertext) % 8) != 0:
        raise ValueError(f"Invalid .ra2mp DES payload length: {len(ciphertext)}")
    dec = des_ecb_crypt(ciphertext, derive_ra2mp_des_key(password), decrypt=True)
    plain_len = struct.unpack_from("<I", dec, 0)[0]
    if plain_len > len(dec) - 4:
        raise ValueError(
            f"Corrupt .ra2mp DES length header {plain_len} > available {len(dec) - 4}"
        )
    return dec[4 : 4 + plain_len]


def ra2mp_v3_compress(raw_map: bytes, header_tag: int = 0) -> bytes:
    """Build V3 inner payload [uint32_le tag, uint32_le uncomp_len, RFC1950 zlib] (@ 0x522d70)."""
    return struct.pack("<II", header_tag & 0xFFFFFFFF, len(raw_map)) + zlib.compress(raw_map)


def ra2mp_v3_decompress(stage1: bytes) -> bytes:
    """Unpack V3 inner payload [4B tag + uint32_le uncomp_len + RFC1950 zlib] (@ 0x522c98)."""
    if len(stage1) <= 8:
        raise ValueError(f"Truncated Ra2mpVer=V3 stage1 payload ({len(stage1)} B)")
    expected_len = struct.unpack_from("<I", stage1, 4)[0]
    out = zlib.decompress(stage1[8:])
    if len(out) != expected_len:
        raise ValueError(f"Ra2mpVer=V3 length mismatch: got {len(out)}, expected {expected_len}")
    return out


def strip_ra2mp_fffe_fake_bom_and_comments(raw_bytes: bytes) -> bytes:
    """Replicate HTEsport.Client 0x5273b6..0x5273de + 0x527620 fake FF FE BOM & ';' byte stripper."""
    if len(raw_bytes) <= 2 or raw_bytes[0] != 0xFF or raw_bytes[1] != 0xFE:
        return raw_bytes
    buf = bytearray()
    i = 0
    n = len(raw_bytes)
    while i < n:
        if raw_bytes[i] == 0x3B:  # ';'
            while i < n and raw_bytes[i] != 0x0A:
                i += 1
            if i < n and raw_bytes[i] == 0x0A:
                buf.append(0x0A)
                i += 1
        else:
            buf.append(raw_bytes[i])
            i += 1
    return bytes(buf[2:])


def normalize_ra2_map_ini_bytes(raw_bytes: bytes) -> bytes:
    """Normalize fake FF FE + GB2312 (0x5273b6), true UTF-16LE BOM, or UTF-8 BOM map INI bytes."""
    if raw_bytes.startswith(b"\xff\xfe"):
        if b"\x00" in raw_bytes[2:66]:
            return raw_bytes[2:].decode("utf-16-le").encode("utf-8")
        return strip_ra2mp_fffe_fake_bom_and_comments(raw_bytes)
    if raw_bytes.startswith(b"\xef\xbb\xbf"):
        return raw_bytes[3:]
    return raw_bytes


def is_valid_ra2_map_ini(raw_bytes: bytes) -> bool:
    """Validate that candidate mp.dat bytes form a real RA2/YR scenario INI, never HTML/ZIP/7z."""
    if not raw_bytes or len(raw_bytes) < 32:
        return False
    if raw_bytes.startswith((b"PK\x03\x04", b"7z\xbc\xaf\x27\x1c", b"Rar!", b"RA2MP1")):
        return False
    norm = normalize_ra2_map_ini_bytes(raw_bytes)
    if b"\x00" in norm[:256]:
        return False
    text = decode_wire_text(norm)
    head_lower = text[:512].lstrip().lower()
    if head_lower.startswith(("<!doctype", "<html", "<?xml", "{\"error\"")):
        return False
    has_map = bool(re.search(r"(?im)^\s*\[map\]\s*$", text))
    has_isomap = bool(re.search(r"(?im)^\s*\[isomappack5\]\s*$", text))
    has_basic = bool(re.search(r"(?im)^\s*\[basic\]\s*$", text))
    has_waypoints = bool(re.search(r"(?im)^\s*\[waypoints\]\s*$", text))
    return has_map and (has_isomap or (has_basic and has_waypoints))


def parse_ra2mp_3txt_meta(raw_3txt: bytes) -> dict:
    """Parse 3.txt [basic] Ra2mpVer (default 'V2' @ 0x527310) and Ares (@ 0x527b3a)."""
    ver = "V2"
    ares = 0
    if not raw_3txt:
        return {"Ra2mpVer": ver, "Ares": ares}
    text = decode_wire_text(normalize_ra2_map_ini_bytes(raw_3txt))
    in_basic = False
    for raw_line in text.splitlines():
        line = raw_line.split(";", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            in_basic = (line[1:-1].strip().lower() == "basic")
            continue
        if in_basic and "=" in line:
            k, v = line.split("=", 1)
            kl = k.strip().lower()
            vs = v.strip()
            if kl == "ra2mpver" and vs:
                ver = vs
            elif kl == "ares" and vs:
                try:
                    ares = int(vs)
                except ValueError:
                    ares = 1 if vs.lower() in ("true", "yes") else 0
    return {"Ra2mpVer": ver, "Ares": ares}


def ra2mp_password_for_version(ra2mp_ver: str) -> str:
    """Return authoritative 1.txt DES-ECB password for Ra2mpVer V2..V6."""
    ver_upper = (ra2mp_ver or "V2").strip().upper()
    if ver_upper == "V4":
        return RA2MP_V4_PASSWORD
    if ver_upper == "V5":
        return RA2MP_V5_PASSWORD
    if ver_upper == "V6":
        return RA2MP_V6_PASSWORD
    return RA2MP_PASSWORD


def pack_ra2mp_archive(
    map_id: str,
    map_bytes: bytes,
    map_title: str = "",
    *,
    ra2mp_ver: str = "V2",
    ares: int = 0,
    extra_files: dict[str, bytes] | None = None,
    compression: int = zipfile.ZIP_DEFLATED,
    include_3txt: bool = True,
) -> bytes:
    """Build an authentic unencrypted PKZIP .ra2mp package (3.txt + DES-ECB V2..V6 / plain 1.txt)."""
    ver_clean = (ra2mp_ver or "V2").strip()
    ver_upper = ver_clean.upper()
    if ver_upper == "V2":
        payload_1txt = ra2mp_des_encrypt_payload(map_bytes, RA2MP_PASSWORD)
    elif ver_upper == "V3":
        payload_1txt = ra2mp_des_encrypt_payload(ra2mp_v3_compress(map_bytes), RA2MP_PASSWORD)
    elif ver_upper in ("V4", "V5", "V6"):
        inner = ra2mp_v3_compress(map_bytes, header_tag=RA2MP_BINKW64_ZLIB_MAGIC)
        payload_1txt = ra2mp_des_encrypt_payload(inner, ra2mp_password_for_version(ver_upper))
    else:
        payload_1txt = map_bytes

    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=compression) as zf:
        if include_3txt:
            meta_lines = ["[basic]", f"Ra2mpVer={ver_clean}"]
            if ares != 0:
                meta_lines.append(f"Ares={int(ares)}")
            if map_title:
                meta_lines.append(f"Name={map_title}")
            zf.writestr("3.txt", ("\r\n".join(meta_lines) + "\r\n").encode("utf-8"))
        zf.writestr("1.txt", payload_1txt)
        for name, raw in (extra_files or {}).items():
            zf.writestr(name, raw)
    return buf.getvalue()


def unpack_ra2mp_archive(
    map_id_or_bytes: str | bytes,
    package_bytes: bytes | None = None,
    *,
    params: list[int] | None = None,
) -> dict:
    """Unpack an authentic .ra2mp PKZIP archive (1.txt + optional 3.txt + ck1i/ck2i/i<N>.ini)."""
    if isinstance(map_id_or_bytes, (bytes, bytearray)):
        map_id = "custom"
        raw_pkg = bytes(map_id_or_bytes)
    else:
        map_id = str(map_id_or_bytes)
        if package_bytes is None:
            raise ValueError("package_bytes is required when map_id is provided")
        raw_pkg = package_bytes

    entries: dict[str, bytes] = {}
    lower_lookup: dict[str, bytes] = {}
    with zipfile.ZipFile(io.BytesIO(raw_pkg), "r") as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            base_name = os.path.basename(info.filename.replace("\\", "/"))
            data = zf.read(info.filename)
            entries[base_name] = data
            lower_lookup[base_name.lower()] = data

    meta = parse_ra2mp_3txt_meta(lower_lookup.get("3.txt", b""))
    ver = meta["Ra2mpVer"]
    ver_upper = ver.upper()
    ares = int(meta["Ares"])

    if "1.txt" not in lower_lookup:
        raise ValueError("Invalid .ra2mp package: missing required 1.txt entry")
    raw_1txt = lower_lookup["1.txt"]

    if ver_upper == "V2":
        stage1 = ra2mp_des_decrypt_payload(raw_1txt, RA2MP_PASSWORD)
        map_bytes = normalize_ra2_map_ini_bytes(stage1)
    elif ver_upper == "V3":
        stage1 = ra2mp_des_decrypt_payload(raw_1txt, RA2MP_PASSWORD)
        map_bytes = normalize_ra2_map_ini_bytes(ra2mp_v3_decompress(stage1))
    elif ver_upper in ("V4", "V5", "V6"):
        stage1 = ra2mp_des_decrypt_payload(raw_1txt, ra2mp_password_for_version(ver_upper))
        if len(stage1) < 8:
            raise ValueError(f"Truncated {ver_upper} Binkw64 stage1 payload ({len(stage1)} B)")
        magic = struct.unpack_from("<I", stage1, 0)[0]
        if magic != RA2MP_BINKW64_ZLIB_MAGIC:
            raise ValueError(
                f"Invalid {ver_upper} Binkw64 magic 0x{magic:08x} != 0x{RA2MP_BINKW64_ZLIB_MAGIC:08x}"
            )
        map_bytes = normalize_ra2_map_ini_bytes(ra2mp_v3_decompress(stage1))
    else:
        map_bytes = normalize_ra2_map_ini_bytes(raw_1txt)

    if not is_valid_ra2_map_ini(map_bytes):
        raise ValueError("Decrypted .ra2mp 1.txt failed RA2 scenario INI validation")

    merged_chunks = [map_bytes.rstrip(b"\r\n") + b"\r\n"]
    cini_files: list[str] = []
    rule_params = list(params) if params is not None else []
    if len(rule_params) > 18 and (int(rule_params[18]) - int(int(rule_params[18]) / 2) * 2) == 1 and "ck1i.txt" in lower_lookup:
        cini_files.append("ck1i.txt")
        merged_chunks.append(normalize_ra2_map_ini_bytes(lower_lookup["ck1i.txt"]).rstrip(b"\r\n") + b"\r\n")
    if len(rule_params) > 19 and (int(rule_params[19]) - int(int(rule_params[19]) / 2) * 2) == 1 and "ck2i.txt" in lower_lookup:
        cini_files.append("ck2i.txt")
        merged_chunks.append(normalize_ra2_map_ini_bytes(lower_lookup["ck2i.txt"]).rstrip(b"\r\n") + b"\r\n")
    if "i1.ini" in lower_lookup:
        # Verified @ 0x5271f4 & 0x528b36: [ecx + 0x7c] in System.Int32[] is 0-based params[29] (30th element)!
        idx_29 = int(rule_params[29]) if len(rule_params) > 29 else 0
        opt_ini = f"i{idx_29 + 1}.ini".lower()
        if opt_ini in lower_lookup:
            cini_files.append(opt_ini)
            merged_chunks.append(normalize_ra2_map_ini_bytes(lower_lookup[opt_ini]).rstrip(b"\r\n") + b"\r\n")

    merged_bytes = b"\r\n".join(merged_chunks)
    stem = map_id[:-6] if map_id.lower().endswith(".ra2mp") else map_id
    return {
        "ra2mp_ver": ver,
        "ares": ares,
        "map_bytes": map_bytes,
        "merged_map_bytes": merged_bytes,
        "cini_files": cini_files if ver_upper in ("V4", "V5", "V6") else [],
        "entries": entries,
        f"{stem}.map": map_bytes,
    }


# ---------------------------------------------------------------------------
# 3b. Byte-Exact HTEsport.Client IniFile (0x5ed740..0x5eecc0) & MakeMap (0x526f4c..0x528f03)
# ---------------------------------------------------------------------------

HT_SPAWNER_XDP_SIZE = 743207
HT_SPAWNER_XDP_CRC32 = 0xC3F6B9BB

HT_MAP_MODE_INI_FILES: dict[int, str] = {
    1: "Standard.ini",
    2: "Standard.ini",
    3: "Cooperative.ini",
    4: "Unholy Alliance.ini",
    5: "Megawealth.ini",
    6: "Land Rush.ini",
    7: "Meat Grinder.ini",
    8: "Naval War.ini",
    9: "Team Alliance.ini",
    10: "Standard.ini",
    11: "PickBox.ini",
    12: "Weeder.ini",
}

# Exact evaluation order in BuildIniList(this, workDir=null) @ 0x52874c..0x528a34
HT_MAKEMAP_PARAM_INI_CHECKS: tuple[tuple[int, str], ...] = (
    (15, "Standard.ini"),
    (20, "Standard.ini"),
    (16, "Standard.ini"),
    (9, "No Spawn Previews.ini"),
    (4, "Brutal AI.ini"),
    (8, "Allies Allowed.ini"),
    (10, "No Dog Engi Eat.ini"),
    (17, "No_France.ini"),
)

_DOTNET_WHITESPACE = " \t\r\n\x0b\x0c\x85\xa0\u3000\ufeff"


def _dotnet_is_null_or_whitespace(s: str) -> bool:
    return (not s) or all(ch in _DOTNET_WHITESPACE for ch in s)


def _dotnet_trim(s: str) -> str:
    return s.strip(_DOTNET_WHITESPACE)


def _dotnet_read_lines(text: str) -> list[str]:
    """Exact .NET StreamReader.ReadLine() splitting on \\r\\n, \\n, or \\r."""
    lines: list[str] = []
    i = 0
    n = len(text)
    start = 0
    while i < n:
        ch = text[i]
        if ch == "\r" or ch == "\n":
            lines.append(text[start:i])
            if ch == "\r" and i + 1 < n and text[i + 1] == "\n":
                i += 2
            else:
                i += 1
            start = i
        else:
            i += 1
    if start < n:
        lines.append(text[start:n])
    return lines


class HTIniFile:
    """Byte-exact replica of HTEsport.Client's IniFile (0x5ed740..0x5eecc0)."""

    def __init__(self) -> None:
        self.sections: list[list] = []  # [[section_name, [[key, value], ...]], ...]
        self._ba_counter = 10000000

    def _find_section_index(self, section_name: str) -> int:
        for idx, sec in enumerate(self.sections):
            if sec[0] == section_name:  # 0x5eebc0 -> 0x7f2ba8 ordinal String.Equals
                return idx
        return -1

    def set_string_value(self, section_name: str, key: str, value: str) -> None:
        if not key or value is None:
            raise ValueError("INI keys cannot have null key names or values.")
        sidx = self._find_section_index(section_name)
        if sidx < 0:
            self.sections.append([section_name, [[key, value]]])
            return
        keys = self.sections[sidx][1]
        for kidx, kv in enumerate(keys):
            if kv[0] == key:  # 0x5eecc0 -> 0x7f2ba8 ordinal String.Equals, replace in-place
                keys[kidx] = [key, value]
                return
        keys.append([key, value])

    def parse_bytes(
        self,
        raw_bytes: bytes,
        *,
        default_encoding: str = "cp936",
        base_dir: str | None = None,
    ) -> "HTIniFile":
        if raw_bytes.startswith(b"\xef\xbb\xbf"):
            text = raw_bytes[3:].decode("utf-8", errors="replace")
        elif raw_bytes.startswith(b"\xff\xfe"):
            text = raw_bytes[2:].decode("utf-16-le", errors="replace")
        elif raw_bytes.startswith(b"\xfe\xff"):
            text = raw_bytes[2:].decode("utf-16-be", errors="replace")
        else:
            text = raw_bytes.decode(default_encoding, errors="replace")

        lines = _dotnet_read_lines(text)
        cur_sidx = -1
        li = 0
        while li < len(lines):
            line = lines[li]
            li += 1
            semi = line.find(";")
            if semi >= 0:
                line = line[:semi]
            if _dotnet_is_null_or_whitespace(line):
                continue
            if line[0] == "[":
                rbr = line.find("]")
                if rbr == -1:
                    continue
                sec_name = line[1:rbr]  # 0x5edc51..0x5edc5a: Substring(1, rbr - 1), no Trim
                sidx = self._find_section_index(sec_name)
                if sidx < 0:
                    self.sections.append([sec_name, []])
                    cur_sidx = len(self.sections) - 1
                else:
                    cur_sidx = sidx
                continue
            if cur_sidx == -1:
                continue
            eq = line.find("=")
            if eq != -1:
                val = _dotnet_trim(line[eq + 1:])
                key = _dotnet_trim(line[:eq])
                if key == "+":
                    key = f"$BA${self._ba_counter:08d}"
                    self._ba_counter += 1
                if val == "$$$TextBlockBegin$$$":
                    tb_lines: list[str] = []
                    while True:
                        if li >= len(lines):
                            raise ValueError(
                                "Encountered end-of-file while reading text block."
                            )
                        tline = _dotnet_trim(lines[li])
                        li += 1
                        if _dotnet_trim(tline) == "$$$TextBlockEnd$$$":
                            break
                        tb_lines.append(tline)
                    val = "\r\n".join(tb_lines)
                self.set_string_value(self.sections[cur_sidx][0], key, val)
            else:
                key = _dotnet_trim(line)
                self.set_string_value(self.sections[cur_sidx][0], key, "")

        # 0x5ede30: optional [INISystem] BasedOn=<filename> inheritance
        ini_sys_idx = self._find_section_index("INISystem")
        if ini_sys_idx >= 0 and base_dir:
            based_on = ""
            for k, v in self.sections[ini_sys_idx][1]:
                if k == "BasedOn":
                    based_on = v
                    break
            if based_on:
                base_path = os.path.join(base_dir, based_on)
                if os.path.isfile(base_path):
                    with open(base_path, "rb") as bf:
                        base_raw = bf.read()
                    parent = HTIniFile().parse_bytes(
                        base_raw,
                        default_encoding="utf-8",
                        base_dir=os.path.dirname(base_path),
                    )
                    parent.merge_with(self)
                    self.sections = parent.sections
        return self

    def merge_with(self, overlay: "HTIniFile") -> "HTIniFile":
        """Replicate IniFile.Consolidate / MergeWith (@ 0x5ed740)."""
        for sec_name, keys in overlay.sections:
            for key, val in keys:
                self.set_string_value(sec_name, key, val)
        return self

    def to_bytes(self, encoding: str = "cp936") -> bytes:
        """Replicate IniFile.WriteToStream (@ 0x5edf00): per-section CRLF + final EOF CRLF."""
        chunks: list[str] = []
        for sec_name, keys in self.sections:
            chunks.append(f"[{sec_name}]\r\n")
            for key, val in keys:
                out_key = "+" if (len(key) == 12 and key.startswith("$BA$")) else key
                chunks.append(f"{out_key}={val}\r\n")
            chunks.append("\r\n")  # 0x5edf7e: CRLF after every section
        chunks.append("\r\n")  # 0x5edfa2: extra final CRLF after section loop
        return "".join(chunks).encode(encoding)


def build_ht_makemap_ini_list(params: list[int] | None = None, map_mode: int = 1) -> list[str]:
    """Replicate BuildIniList(this, workDir=null) (@ 0x52871c, 0x528e28, 0x528e8c)."""
    p = list(params) if params is not None else []
    selected: list[str] = []
    for idx, filename in HT_MAKEMAP_PARAM_INI_CHECKS:
        if idx < len(p):
            v = int(p[idx])
            # C# signed remainder: v % 2 == 1
            rem = v - int(v / 2) * 2
            if rem == 1:
                selected.append(filename)
    selected.append(HT_MAP_MODE_INI_FILES.get(int(map_mode), "Standard.ini"))
    return selected


def synthesize_ht_mp_dat(
    base_map_bytes: bytes,
    *,
    params: list[int] | None = None,
    map_mode: int = 1,
    ini2_dir: str | None = None,
    ini2_overrides: dict[str, bytes] | None = None,
    is_ra2mp_v2_v3: bool = False,
) -> bytes:
    """Synthesize byte-exact plaintext mp.dat matching HTEsport.Client MakeMap (0x526f4c..0x528e26)."""
    src = base_map_bytes
    if is_ra2mp_v2_v3 and len(src) > 2 and src[0] == 0xFF and src[1] == 0xFE:
        src = strip_ra2mp_fffe_fake_bom_and_comments(src)

    base_ini = HTIniFile().parse_bytes(src, default_encoding="cp936")
    for ini_name in build_ht_makemap_ini_list(params, map_mode):
        raw_rule: bytes | None = None
        rule_base_dir: str | None = None
        if ini2_overrides is not None and ini_name in ini2_overrides:
            raw_rule = ini2_overrides[ini_name]
        elif ini2_dir is not None:
            candidate = os.path.join(ini2_dir, ini_name)
            if os.path.isfile(candidate):
                with open(candidate, "rb") as rf:
                    raw_rule = rf.read()
                rule_base_dir = ini2_dir
        if raw_rule is not None:
            # 0x5ed820 IniFile(path) uses UTF8Encoding(false)
            overlay_ini = HTIniFile().parse_bytes(
                raw_rule, default_encoding="utf-8", base_dir=rule_base_dir
            )
            base_ini.merge_with(overlay_ini)
    return base_ini.to_bytes("cp936")


def _gf2_matrix_times(mat: list[int], vec: int) -> int:
    acc = 0
    idx = 0
    while vec:
        if vec & 1:
            acc ^= mat[idx]
        vec >>= 1
        idx += 1
    return acc


def _gf2_matrix_square(sq: list[int], mat: list[int]) -> None:
    for n in range(32):
        sq[n] = _gf2_matrix_times(mat, mat[n])


def crc32_ieee_combine(crc1: int, crc2: int, len2: int) -> int:
    """Combine CRC32_IEEE(0, A) and CRC32_IEEE(0, B) into CRC32_IEEE(0, A + B) in O(log len2)."""
    crc1 &= 0xFFFFFFFF
    crc2 &= 0xFFFFFFFF
    if len2 <= 0:
        return crc1
    odd = [0xEDB88320] + [1 << i for i in range(31)]
    even = [0] * 32
    _gf2_matrix_square(even, odd)
    _gf2_matrix_square(odd, even)
    rem = int(len2)
    while True:
        _gf2_matrix_square(even, odd)
        if rem & 1:
            crc1 = _gf2_matrix_times(even, crc1)
        rem >>= 1
        if rem == 0:
            break
        _gf2_matrix_square(odd, even)
        if rem & 1:
            crc1 = _gf2_matrix_times(odd, crc1)
        rem >>= 1
        if rem == 0:
            break
    return (crc1 ^ crc2) & 0xFFFFFFFF


def compute_cncnet_tunnel_xor_key(
    mp_dat_bytes: bytes,
    spawner_xdp_bytes: bytes | None = None,
    game_id: int = 0,
    *,
    spawner_xdp_crc32: int = HT_SPAWNER_XDP_CRC32,
    spawner_xdp_size: int = HT_SPAWNER_XDP_SIZE,
) -> dict:
    """Replicate gamemd-spawn.exe 0x00b7ba6c..0x00b7bb8f [0x00bb3440] tunnel packet XOR key."""
    crc1 = zlib.crc32(mp_dat_bytes) & 0xFFFFFFFF
    if spawner_xdp_bytes is not None:
        crc2 = zlib.crc32(spawner_xdp_bytes, crc1) & 0xFFFFFFFF
    else:
        crc2 = crc32_ieee_combine(crc1, spawner_xdp_crc32, spawner_xdp_size)
    game_id_u32 = int(game_id) & 0xFFFFFFFF
    xor_key = (crc2 + ((game_id_u32 >> 16) & 0xFFFF)) & 0xFFFFFFFF
    return {
        "mp_dat_crc32": crc1,
        "combined_crc32": crc2,
        "xor_key": xor_key,
    }


def synthesize_ht_binkw64_cini_mp_dat(
    base_map_bytes: bytes,
    cini_blobs: list[bytes],
    *,
    encoding: str = "cp936",
) -> bytes:
    """Replicate Binkw64.dll (0x1001f8a0..0x1001fc50) V4/V5/V6 CINI= serializer.

    Verified bit-for-bit against live Wine /proc/<pid>/mem [0x00bb3440]:
    1. Single CRLF between sections (no blank line) and single CRLF at EOF.
    2. Skip empty sections with zero key-value lines.
    3. Trim left-hand key only; preserve right-hand value whitespace verbatim after ';' strip.
    4. Keep multiple '+=' keys distinct, match section & regular key names case-sensitively
       in-place, and serialize in GB2312/CP936.
    """
    sections: list[list] = []
    sec_index: dict[str, int] = {}
    plus_seq = 0

    def ingest(raw: bytes, default_enc: str) -> None:
        nonlocal plus_seq
        if raw.startswith(b"\xef\xbb\xbf"):
            txt = raw[3:].decode("utf-8", errors="replace")
        elif raw.startswith(b"\xff\xfe"):
            if b"\x00" in raw[2:66]:
                txt = raw[2:].decode("utf-16-le", errors="replace")
            else:
                txt = strip_ra2mp_fffe_fake_bom_and_comments(raw).decode(default_enc, errors="replace")
        else:
            txt = raw.decode(default_enc, errors="replace")

        cur_sidx = -1
        for raw_line in _dotnet_read_lines(txt):
            semi = raw_line.find(";")
            line = raw_line[:semi] if semi >= 0 else raw_line
            if _dotnet_is_null_or_whitespace(line):
                continue
            stripped_lead = line.lstrip(" \t")
            if stripped_lead.startswith("["):
                rbr = stripped_lead.find("]")
                if rbr == -1:
                    continue
                sec_name = stripped_lead[1:rbr]
                if sec_name not in sec_index:
                    sec_index[sec_name] = len(sections)
                    sections.append([sec_name, []])
                cur_sidx = sec_index[sec_name]
                continue
            if cur_sidx < 0 or "=" not in line:
                continue
            eq = line.find("=")
            key = _dotnet_trim(line[:eq])
            if not key:
                continue
            val = line[eq + 1:]
            keys = sections[cur_sidx][1]
            if key == "+":
                plus_seq += 1
                keys.append([f"$PLUS${plus_seq}", val])
            else:
                replaced = False
                for kv in keys:
                    if kv[0] == key:
                        kv[1] = val
                        replaced = True
                        break
                if not replaced:
                    keys.append([key, val])

    ingest(base_map_bytes, encoding)
    for overlay in cini_blobs:
        if overlay:
            ingest(overlay, "utf-8")

    out_lines: list[str] = []
    for sec_name, keys in sections:
        if not keys:
            continue
        out_lines.append(f"[{sec_name}]\r\n")
        for key, val in keys:
            out_key = "+" if key.startswith("$PLUS$") else key
            out_lines.append(f"{out_key}={val}\r\n")
    return "".join(out_lines).encode(encoding)


# ---------------------------------------------------------------------------
# 3b. Pure-Python 7-Zip (.7z LZMA2) Archive Builder/Extractor & v1.9 Updater
# ---------------------------------------------------------------------------

SEVENZIP_SIGNATURE = b"7z\xbc\xaf\x27\x1c"


def _encode_7z_uint64(val: int) -> bytes:
    val = int(val)
    if val < 0 or val >= (1 << 64):
        raise ValueError(f"7z uint64 out of range: {val}")
    if val < 0x80:
        return bytes([val])
    for extra in range(1, 8):
        if val < (1 << (7 * (extra + 1))):
            prefix = (0xFF00 >> extra) & 0xFF
            high = (val >> (8 * extra)) & ((0x80 >> extra) - 1)
            tail = bytes((val >> (8 * j)) & 0xFF for j in range(extra))
            return bytes([prefix | high]) + tail
    return b"\xff" + struct.pack("<Q", val)


def _decode_7z_uint64(buf: bytes, pos: int) -> tuple[int, int]:
    if pos >= len(buf):
        raise ValueError("Unexpected EOF reading 7z uint64")
    first = buf[pos]
    pos += 1
    mask = 0x80
    value = 0
    for i in range(8):
        if (first & mask) == 0:
            high_part = first & (mask - 1)
            return value | (high_part << (i * 8)), pos
        if pos >= len(buf):
            raise ValueError("Truncated 7z uint64")
        value |= buf[pos] << (i * 8)
        pos += 1
        mask >>= 1
    return value, pos


def _encode_7z_bool_vector(flags: list[bool], *, all_defined_flag: bool = False) -> bytes:
    if all_defined_flag and all(flags):
        return b"\x01"
    out = bytearray((len(flags) + 7) // 8)
    for idx, flg in enumerate(flags):
        if flg:
            out[idx // 8] |= 0x80 >> (idx % 8)
    return (b"\x00" + bytes(out)) if all_defined_flag else bytes(out)


def _decode_7z_bool_vector(
    buf: bytes,
    pos: int,
    count: int,
    *,
    all_defined_flag: bool = False,
) -> tuple[list[bool], int]:
    if count <= 0:
        return [], pos
    if all_defined_flag:
        if pos >= len(buf):
            raise ValueError("Truncated 7z allDefined byte")
        all_def = buf[pos]
        pos += 1
        if all_def != 0:
            return [True] * count, pos
    nbytes = (count + 7) // 8
    if pos + nbytes > len(buf):
        raise ValueError("Truncated 7z bool vector")
    raw = buf[pos : pos + nbytes]
    pos += nbytes
    res = [bool(raw[i // 8] & (0x80 >> (i % 8))) for i in range(count)]
    return res, pos


def build_7z_archive(entries: dict[str, bytes]) -> bytes:
    """Build a valid standard 7-Zip v0.4 solid LZMA2 archive using Python stdlib lzma only."""
    ordered = [(name.replace("\\", "/").lstrip("/"), bytes(raw)) for name, raw in entries.items()]
    non_empty = [(name, raw) for name, raw in ordered if len(raw) > 0]
    empty_flags = [len(raw) == 0 for _, raw in ordered]

    if non_empty:
        solid_plain = b"".join(raw for _, raw in non_empty)
        pack_data = lzma.compress(
            solid_plain,
            format=lzma.FORMAT_RAW,
            filters=[{"id": lzma.FILTER_LZMA2, "dict_size": 1 << 20}],
        )
        solid_crc = zlib.crc32(solid_plain) & 0xFFFFFFFF

        pack_info = (
            b"\x06"  # kPackInfo
            + _encode_7z_uint64(0)
            + _encode_7z_uint64(1)
            + b"\x09"  # kSize
            + _encode_7z_uint64(len(pack_data))
            + b"\x00"  # kEnd
        )
        # LZMA2 coder: mainByte=0x21 (idSize=1, hasAttrs=1), methodId=0x21, propLen=1, prop=0x10 (1 MiB dict)
        unpack_info = (
            b"\x07"  # kUnpackInfo
            + b"\x0b"  # kFolder
            + _encode_7z_uint64(1)
            + b"\x00"  # external = 0
            + _encode_7z_uint64(1)
            + b"\x21\x21\x01\x10"
            + b"\x0c"  # kCodersUnpackSize
            + _encode_7z_uint64(len(solid_plain))
            + b"\x0a"  # kCRC
            + b"\x01"
            + struct.pack("<I", solid_crc)
            + b"\x00"  # kEnd
        )
        if len(non_empty) > 1:
            sub_sizes = b"".join(_encode_7z_uint64(len(raw)) for _, raw in non_empty[:-1])
            sub_crcs = b"".join(
                struct.pack("<I", zlib.crc32(raw) & 0xFFFFFFFF) for _, raw in non_empty
            )
            substreams_info = (
                b"\x08"  # kSubStreamsInfo
                + b"\x0d"  # kNumUnpackStream
                + _encode_7z_uint64(len(non_empty))
                + b"\x09"  # kSize
                + sub_sizes
                + b"\x0a"  # kCRC
                + b"\x01"
                + sub_crcs
                + b"\x00"  # kEnd
            )
        else:
            substreams_info = b""
        main_streams = b"\x04" + pack_info + unpack_info + substreams_info + b"\x00"
    else:
        pack_data = b""
        main_streams = b""

    files_props = bytearray()
    if any(empty_flags):
        emp_stream_vec = _encode_7z_bool_vector(empty_flags, all_defined_flag=False)
        files_props += b"\x0e" + _encode_7z_uint64(len(emp_stream_vec)) + emp_stream_vec
        num_empty = sum(1 for flg in empty_flags if flg)
        emp_file_vec = _encode_7z_bool_vector([True] * num_empty, all_defined_flag=False)
        files_props += b"\x0f" + _encode_7z_uint64(len(emp_file_vec)) + emp_file_vec

    names_utf16 = b"\x00" + b"".join(name.encode("utf-16-le") + b"\x00\x00" for name, _ in ordered)
    files_props += b"\x11" + _encode_7z_uint64(len(names_utf16)) + names_utf16

    files_info = b"\x05" + _encode_7z_uint64(len(ordered)) + bytes(files_props) + b"\x00"
    header = b"\x01" + main_streams + files_info + b"\x00"

    next_header_offset = len(pack_data)
    next_header_size = len(header)
    next_header_crc = zlib.crc32(header) & 0xFFFFFFFF
    start_header_body = struct.pack("<QQI", next_header_offset, next_header_size, next_header_crc)
    start_header_crc = zlib.crc32(start_header_body) & 0xFFFFFFFF
    sig_header = SEVENZIP_SIGNATURE + b"\x00\x04" + struct.pack("<I", start_header_crc) + start_header_body
    return sig_header + pack_data + header


def extract_7z_archive(archive_bytes: bytes) -> dict[str, bytes]:
    """Pure-Python 7-Zip extractor supporting Copy, LZMA1, LZMA2, kEncodedHeader, and empty files."""
    if len(archive_bytes) < 32 or archive_bytes[:6] != SEVENZIP_SIGNATURE:
        raise ValueError("Invalid 7z archive signature")
    start_crc = struct.unpack_from("<I", archive_bytes, 8)[0]
    if (zlib.crc32(archive_bytes[12:32]) & 0xFFFFFFFF) != start_crc:
        raise ValueError("7z StartHeader CRC32 mismatch")
    next_off, next_sz, next_crc = struct.unpack_from("<QQI", archive_bytes, 12)
    abs_hdr = 32 + next_off
    if abs_hdr + next_sz > len(archive_bytes):
        raise ValueError("7z NextHeader out of bounds")
    hdr = archive_bytes[abs_hdr : abs_hdr + next_sz]
    if (zlib.crc32(hdr) & 0xFFFFFFFF) != next_crc:
        raise ValueError("7z NextHeader CRC32 mismatch")

    def parse_streams_info(buf: bytes, pos: int) -> tuple[dict, int]:
        pack_pos = 0
        pack_sizes: list[int] = []
        folders: list[dict] = []
        substream_sizes: list[list[int]] = []
        while True:
            nid = buf[pos]
            pos += 1
            if nid == 0x00:
                break
            if nid == 0x06:  # kPackInfo
                pack_pos, pos = _decode_7z_uint64(buf, pos)
                num_pack, pos = _decode_7z_uint64(buf, pos)
                while True:
                    pid = buf[pos]
                    pos += 1
                    if pid == 0x00:
                        break
                    if pid == 0x09:
                        pack_sizes = []
                        for _ in range(num_pack):
                            sz, pos = _decode_7z_uint64(buf, pos)
                            pack_sizes.append(sz)
                    elif pid == 0x0A:
                        defs, pos = _decode_7z_bool_vector(buf, pos, num_pack, all_defined_flag=True)
                        pos += 4 * sum(1 for d in defs if d)
                    else:
                        skip, pos = _decode_7z_uint64(buf, pos)
                        pos += skip
            elif nid == 0x07:  # kUnpackInfo
                if buf[pos] != 0x0B:
                    raise ValueError("Expected kFolder in 7z UnpackInfo")
                pos += 1
                num_folders, pos = _decode_7z_uint64(buf, pos)
                if buf[pos] != 0:
                    raise ValueError("Unsupported external 7z folder")
                pos += 1
                folders = []
                for _ in range(num_folders):
                    num_coders, pos = _decode_7z_uint64(buf, pos)
                    if num_coders != 1:
                        raise ValueError("Only single-coder 7z folders supported")
                    mb = buf[pos]
                    pos += 1
                    id_sz = mb & 0x0F
                    method_id = buf[pos : pos + id_sz]
                    pos += id_sz
                    if mb & 0x10:
                        _, pos = _decode_7z_uint64(buf, pos)
                        _, pos = _decode_7z_uint64(buf, pos)
                    props = b""
                    if mb & 0x20:
                        plen, pos = _decode_7z_uint64(buf, pos)
                        props = buf[pos : pos + plen]
                        pos += plen
                    folders.append({"method_id": method_id, "props": props, "unpack_size": 0, "crc": None})
                while True:
                    uid = buf[pos]
                    pos += 1
                    if uid == 0x00:
                        break
                    if uid == 0x0C:
                        for f in folders:
                            f["unpack_size"], pos = _decode_7z_uint64(buf, pos)
                    elif uid == 0x0A:
                        defs, pos = _decode_7z_bool_vector(buf, pos, len(folders), all_defined_flag=True)
                        for idx, d in enumerate(defs):
                            if d:
                                folders[idx]["crc"] = struct.unpack_from("<I", buf, pos)[0]
                                pos += 4
                    else:
                        skip, pos = _decode_7z_uint64(buf, pos)
                        pos += skip
            elif nid == 0x08:  # kSubStreamsInfo
                counts = [1] * len(folders)
                explicit_sizes: list[list[int]] = []
                while True:
                    sid = buf[pos]
                    pos += 1
                    if sid == 0x00:
                        break
                    if sid == 0x0D:
                        for i in range(len(folders)):
                            counts[i], pos = _decode_7z_uint64(buf, pos)
                    elif sid == 0x09:
                        explicit_sizes = []
                        for i, cnt in enumerate(counts):
                            if cnt <= 0:
                                explicit_sizes.append([])
                            else:
                                szs = []
                                acc = 0
                                for _ in range(cnt - 1):
                                    s, pos = _decode_7z_uint64(buf, pos)
                                    szs.append(s)
                                    acc += s
                                szs.append(max(0, folders[i]["unpack_size"] - acc))
                                explicit_sizes.append(szs)
                    elif sid == 0x0A:
                        unk = sum(
                            cnt for i, cnt in enumerate(counts) if cnt != 1 or folders[i]["crc"] is None
                        )
                        defs, pos = _decode_7z_bool_vector(buf, pos, unk, all_defined_flag=True)
                        pos += 4 * sum(1 for d in defs if d)
                    else:
                        skip, pos = _decode_7z_uint64(buf, pos)
                        pos += skip
                substream_sizes = explicit_sizes or [[folders[i]["unpack_size"]] for i in range(len(folders))]
            else:
                skip, pos = _decode_7z_uint64(buf, pos)
                pos += skip
        if not substream_sizes:
            substream_sizes = [[f["unpack_size"]] for f in folders]
        return {
            "pack_pos": pack_pos,
            "pack_sizes": pack_sizes,
            "folders": folders,
            "substream_sizes": substream_sizes,
        }, pos

    def unpack_streams(spec: dict) -> list[bytes]:
        cur_off = 32 + spec["pack_pos"]
        chunks: list[bytes] = []
        for idx, f in enumerate(spec["folders"]):
            psz = spec["pack_sizes"][idx]
            packed = archive_bytes[cur_off : cur_off + psz]
            cur_off += psz
            mid = f["method_id"]
            usz = f["unpack_size"]
            if mid == b"\x00":
                raw_folder = packed[:usz]
            elif mid == b"\x21":
                raw_folder = lzma.decompress(
                    packed,
                    format=lzma.FORMAT_RAW,
                    filters=[{"id": lzma.FILTER_LZMA2}],
                )[:usz]
            elif mid == b"\x03\x01\x01":
                prop_b = f["props"][0]
                pb = prop_b // 45
                rem = prop_b % 45
                lp = rem // 9
                lc = rem % 9
                dict_sz = struct.unpack_from("<I", f["props"], 1)[0] if len(f["props"]) >= 5 else (1 << 23)
                dec = lzma.LZMADecompressor(
                    format=lzma.FORMAT_RAW,
                    filters=[{"id": lzma.FILTER_LZMA1, "lc": lc, "lp": lp, "pb": pb, "dict_size": max(4096, dict_sz)}],
                )
                raw_folder = dec.decompress(packed, max_length=usz)
            else:
                raise ValueError(f"Unsupported 7z coder {mid.hex()}")
            if f["crc"] is not None and (zlib.crc32(raw_folder) & 0xFFFFFFFF) != f["crc"]:
                raise ValueError("7z folder unpacked CRC32 mismatch")
            soff = 0
            for ssz in spec["substream_sizes"][idx]:
                chunks.append(raw_folder[soff : soff + ssz])
                soff += ssz
        return chunks

    pos = 0
    if hdr[pos] == 0x17:  # kEncodedHeader
        enc_spec, _ = parse_streams_info(hdr, 1)
        hdr = unpack_streams(enc_spec)[0]
        pos = 0
    if hdr[pos] != 0x01:
        raise ValueError(f"Expected 7z kHeader 0x01, got 0x{hdr[pos]:02x}")
    pos += 1

    main_spec: dict | None = None
    num_files = 0
    empty_streams: list[bool] = []
    file_names: list[str] = []

    while pos < len(hdr):
        hid = hdr[pos]
        pos += 1
        if hid == 0x00:
            break
        if hid == 0x04:
            main_spec, pos = parse_streams_info(hdr, pos)
        elif hid == 0x05:
            num_files, pos = _decode_7z_uint64(hdr, pos)
            empty_streams = [False] * num_files
            while True:
                ptype = hdr[pos]
                pos += 1
                if ptype == 0x00:
                    break
                psize, pos = _decode_7z_uint64(hdr, pos)
                pdata = hdr[pos : pos + psize]
                pos += psize
                if ptype == 0x0E:
                    empty_streams, _ = _decode_7z_bool_vector(pdata, 0, num_files, all_defined_flag=False)
                elif ptype == 0x11:
                    raw_names = pdata[1:]
                    file_names = [s for s in raw_names.decode("utf-16-le").split("\x00") if s]

    sub_payloads = unpack_streams(main_spec) if main_spec is not None else []
    out: dict[str, bytes] = {}
    sub_idx = 0
    for i in range(num_files):
        fname = file_names[i] if i < len(file_names) else f"file_{i}"
        if i < len(empty_streams) and empty_streams[i]:
            out[fname] = b""
        else:
            out[fname] = sub_payloads[sub_idx] if sub_idx < len(sub_payloads) else b""
            sub_idx += 1
    return out


def _default_http_get(url: str, timeout_sec: float) -> tuple[int, bytes]:
    req = urllib.request.Request(url, method="GET", headers={"User-Agent": "RA2HTUpdater/1.9"})
    try:
        with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
            return int(resp.status), resp.read()
    except urllib.error.HTTPError as exc:
        return int(exc.code), b""


def _toggle_http_scheme(url: str) -> str | None:
    if url.startswith("http://"):
        return "https://" + url[len("http://") :]
    if url.startswith("https://"):
        return "http://" + url[len("https://") :]
    return None


def probe_ht_cdn_base_url(
    primary_url: str,
    backup_url: str,
    *,
    timeout_sec: float = 3.0,
    try_toggle_scheme: bool = True,
    http_get=None,
) -> str:
    """Replicate CheckUpdateUrl (0x5142ac) / CheckMapUrl (0x514314) -> ProbeURL (0x514e20).

    Probes GET <baseUrl>1.txt (3.0s timeout) requiring HTTP 200 and exact 1-byte body '1',
    toggling http:// <-> https:// once on failure before probing backup_url.
    """
    getter = http_get or _default_http_get
    candidates: list[str] = []
    for raw_base, allow_toggle in ((primary_url, try_toggle_scheme), (backup_url, False)):
        if not raw_base:
            continue
        norm = raw_base if raw_base.endswith("/") else (raw_base + "/")
        candidates.append(norm)
        if allow_toggle:
            toggled = _toggle_http_scheme(norm)
            if toggled and toggled not in candidates:
                candidates.append(toggled)

    for base in candidates:
        try:
            status, body = getter(base + "1.txt", timeout_sec)
            if status == 200 and body == b"1":
                return base
        except Exception:
            continue

    fallback = backup_url or primary_url
    return fallback if fallback.endswith("/") else (fallback + "/")


def download_with_ht_cdn_failover(
    rel_path: str,
    primary_base: str,
    backup_base: str | None = None,
    *,
    timeout_sec: float = 5.0,
    http_get=None,
) -> tuple[bytes, str]:
    """Download rel_path with mandatory per-file failover to backup_base (:90 / :91)."""
    getter = http_get or _default_http_get
    clean_rel = rel_path.replace("\\", "/").lstrip("/")
    bases: list[str] = []
    for b in (primary_base, backup_base):
        if b:
            nb = b if b.endswith("/") else (b + "/")
            if nb not in bases:
                bases.append(nb)

    last_err: Exception | None = None
    for base in bases:
        url = base + clean_rel
        try:
            status, body = getter(url, timeout_sec)
            if status == 200 and body:
                return body, url
            last_err = FileNotFoundError(f"HTTP {status} for {url}")
        except Exception as exc:
            last_err = exc
    raise last_err or FileNotFoundError(f"Failed to download {clean_rel}")


def normalize_ht_update_rel_path(raw_path: str) -> str:
    return (raw_path or "").replace("\\", "/").strip().lstrip("/")


def is_ipad_whitelisted_update_path(raw_path: str) -> str | None:
    """Return 'ini2' for RA2/INI2/*, 'installn' for RA2/Res/InstallN.dat, else None."""
    norm_lower = normalize_ht_update_rel_path(raw_path).lower()
    if norm_lower.startswith("ra2/ini2/") and norm_lower.endswith(".ini"):
        return "ini2"
    if norm_lower == "ra2/res/installn.dat":
        return "installn"
    return None


def plan_ht_update_downloads(
    update_data: dict,
    local_files: dict[str, bytes | None],
    *,
    ipad_whitelist_only: bool = True,
    local_spawner_xdp_crc32: int | None = None,
    cached_installn_crc32: int | None = None,
) -> list[dict]:
    """Replicate AutoUpdater.UpdateFunc (0x563e50..0x563fd0) IfExistThenUpdate & CRC32_IEEE."""
    norm_local = {
        normalize_ht_update_rel_path(k).lower(): v
        for k, v in (local_files or {}).items()
    }
    planned: list[dict] = []
    for fi in update_data.get("Files", []):
        raw_path = fi.get("Path", "")
        norm_rel = normalize_ht_update_rel_path(raw_path)
        norm_key = norm_rel.lower()
        target_crc = int(fi.get("CRC", 0)) & 0xFFFFFFFF
        down_rel = fi.get("Down", "")
        if_exist = bool(fi.get("IfExistThenUpdate", False))

        kind = is_ipad_whitelisted_update_path(raw_path)
        if ipad_whitelist_only and kind is None:
            continue

        if ipad_whitelist_only and kind == "installn":
            # Skip 2.75 MB InstallN89.7z when server CRC == baseline 0xb3ede000 and local MIX
            # spawner.xdp already matches 0xc3f6b9bb (or cached InstallN CRC matches target_crc).
            if cached_installn_crc32 is not None and (int(cached_installn_crc32) & 0xFFFFFFFF) == target_crc:
                continue
            if (
                target_crc == HT_INSTALLN89_CRC32
                and local_spawner_xdp_crc32 is not None
                and (int(local_spawner_xdp_crc32) & 0xFFFFFFFF) == HT_SPAWNER_XDP_CRC32
            ):
                continue

        existing = norm_local.get(norm_key)
        if if_exist and existing is None:
            continue
        actual_crc = (zlib.crc32(existing) & 0xFFFFFFFF) if existing is not None else 0
        if existing is None or actual_crc != target_crc:
            planned.append({
                "Path": raw_path,
                " normalized_path": norm_rel,
                "normalized_path": norm_rel,
                "CRC": target_crc,
                "Down": down_rel,
                "IfExistThenUpdate": if_exist,
                "kind": kind or "win32",
            })
            planned[-1].pop(" normalized_path", None)
    return planned


def sync_ht_dynamic_updates(
    update_data: dict,
    app_support_htupdate_dir: str,
    *,
    backup_update_url: str = HT_BACKUP_UPDATE_URL,
    local_spawner_xdp_crc32: int | None = HT_SPAWNER_XDP_CRC32,
    http_get=None,
) -> dict:
    """Reference v1.9 mtype=306 dynamic updater into <Application Support>/RA2/HTUpdate/."""
    os.makedirs(app_support_htupdate_dir, exist_ok=True)
    crc_stamp_path = os.path.join(app_support_htupdate_dir, "installn_crc32.txt")
    cached_spawner_path = os.path.join(app_support_htupdate_dir, "spawner.xdp")

    cached_installn_crc: int | None = None
    if os.path.isfile(crc_stamp_path) and os.path.isfile(cached_spawner_path):
        try:
            with open(crc_stamp_path, "r", encoding="ascii") as sf:
                cached_installn_crc = int(sf.read().strip(), 0) & 0xFFFFFFFF
        except ValueError:
            cached_installn_crc = None

    local_map: dict[str, bytes | None] = {}
    for fi in update_data.get("Files", []):
        norm_rel = normalize_ht_update_rel_path(fi.get("Path", ""))
        disk_p = os.path.join(app_support_htupdate_dir, *norm_rel.split("/"))
        if os.path.isfile(disk_p):
            with open(disk_p, "rb") as rf:
                local_map[norm_rel] = rf.read()

    pending = plan_ht_update_downloads(
        update_data,
        local_map,
        ipad_whitelist_only=True,
        local_spawner_xdp_crc32=local_spawner_xdp_crc32,
        cached_installn_crc32=cached_installn_crc,
    )
    if not pending:
        return {"downloaded": [], "extracted_files": []}

    probed_base = probe_ht_cdn_base_url(
        update_data.get("DownloadURL", HT_PRIMARY_UPDATE_URL),
        backup_update_url,
        http_get=http_get,
    )
    downloaded_urls: list[str] = []
    extracted_paths: list[str] = []

    for item in pending:
        arc_bytes, used_url = download_with_ht_cdn_failover(
            item["Down"],
            probed_base,
            backup_update_url,
            http_get=http_get,
        )
        downloaded_urls.append(used_url)
        entries = extract_7z_archive(arc_bytes)

        if item["kind"] == "installn":
            inner_dat = None
            for ename, eraw in entries.items():
                if ename.replace("\\", "/").lower().endswith("installn.dat"):
                    inner_dat = eraw
                    break
            if inner_dat is None:
                raise ValueError("InstallN archive missing InstallN.dat entry")
            if (zlib.crc32(inner_dat) & 0xFFFFFFFF) != item["CRC"]:
                raise ValueError("InstallN.dat CRC32 mismatch against UpdateData.Files")
            nested_entries = extract_7z_archive(inner_dat)
            spawner_bytes = None
            for nname, nraw in nested_entries.items():
                if os.path.basename(nname.replace("\\", "/")).lower() == "spawner.xdp":
                    spawner_bytes = nraw
                    break
            if spawner_bytes is None:
                raise ValueError("Nested InstallN.dat archive missing spawner.xdp")
            with open(cached_spawner_path, "wb") as wf:
                wf.write(spawner_bytes)
            with open(crc_stamp_path, "w", encoding="ascii") as sf:
                sf.write(f"0x{item['CRC']:08x}\n")
            extracted_paths.append(cached_spawner_path)
        else:
            for ename, eraw in entries.items():
                clean_rel = normalize_ht_update_rel_path(ename)
                if not clean_rel or ".." in clean_rel.split("/"):
                    continue
                dst = os.path.join(app_support_htupdate_dir, *clean_rel.split("/"))
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                with open(dst, "wb") as wf:
                    wf.write(eraw)
                extracted_paths.append(dst)
            sentinel_dst = os.path.join(app_support_htupdate_dir, *item["normalized_path"].split("/"))
            if not os.path.isfile(sentinel_dst):
                raise ValueError(f"Expected sentinel {item['normalized_path']} missing after 7z extract")
            with open(sentinel_dst, "rb") as vf:
                actual_crc = zlib.crc32(vf.read()) & 0xFFFFFFFF
            if actual_crc != item["CRC"]:
                raise ValueError(
                    f"Sentinel {item['normalized_path']} CRC32 0x{actual_crc:08x} != 0x{item['CRC']:08x}"
                )

    return {"downloaded": downloaded_urls, "extracted_files": extracted_paths}


def build_zlb_raw_lzma1_installer_slice(
    raw_uncompressed: bytes,
    *,
    dict_size: int = 0x00800000,
) -> bytes:
    """Encode raw bytes into Inno Setup 'zlb\\x1a' + 5B LZMA1 header (5d 00 00 80 00) + raw LZMA1 stream."""
    props_byte = (2 * 5 + 0) * 9 + 3  # lc=3, lp=0, pb=2 -> 0x5d
    header_5b = struct.pack("<BI", props_byte, int(dict_size))
    comp = lzma.LZMACompressor(
        format=lzma.FORMAT_RAW,
        filters=[{"id": lzma.FILTER_LZMA1, "lc": 3, "lp": 0, "pb": 2, "dict_size": int(dict_size)}],
    )
    lzma_body = comp.compress(raw_uncompressed) + comp.flush()
    return HT_INSTALLER_ZLB_MAGIC + header_5b + lzma_body


def extract_ht_bundled_maps_from_zlb_lzma1_range(
    range_chunk: bytes,
    *,
    slice_table: dict[str, tuple[int, int, int, int]] | None = None,
) -> dict[str, bytes]:
    """Extract and CRC32-verify bundled official maps from an HTTP 206 'zlb\\x1a' + raw LZMA1 slice."""
    if len(range_chunk) < 10 or range_chunk[:4] != HT_INSTALLER_ZLB_MAGIC:
        raise ValueError("Invalid Inno Setup stream magic (expected b'zlb\\x1a')")
    table = slice_table or HT_INSTALLER_BUNDLED_MAP_SLICES
    max_end = max(info[1] for info in table.values())
    props_byte = range_chunk[4]
    if props_byte >= 9 * 5 * 5:
        raise ValueError(f"Invalid LZMA1 properties byte: 0x{props_byte:02x}")
    dict_size = max(4096, struct.unpack_from("<I", range_chunk, 5)[0])
    lc = props_byte % 9
    rem = props_byte // 9
    lp = rem % 5
    pb = rem // 5
    dec = lzma.LZMADecompressor(
        format=lzma.FORMAT_RAW,
        filters=[{"id": lzma.FILTER_LZMA1, "lc": lc, "lp": lp, "pb": pb, "dict_size": dict_size}],
    )
    decompressed = dec.decompress(range_chunk[9:], max_length=max_end)
    if len(decompressed) < max_end:
        raise ValueError(f"Truncated LZMA1 stream ({len(decompressed)} < {max_end})")
    extracted: dict[str, bytes] = {}
    for k, (start_off, end_off, exp_len, exp_crc) in table.items():
        raw_map = decompressed[start_off:end_off]
        if len(raw_map) != exp_len:
            raise ValueError(f"Length mismatch for {k}: {len(raw_map)} != {exp_len}")
        actual_crc = zlib.crc32(raw_map) & 0xFFFFFFFF
        if actual_crc != (exp_crc & 0xFFFFFFFF):
            raise ValueError(f"CRC32 mismatch for {k}: 0x{actual_crc:08x} != 0x{exp_crc:08x}")
        if not is_valid_ra2_map_ini(raw_map):
            raise ValueError(f"Extracted official map {k} failed RA2 scenario INI validation")
        extracted[k.lower()] = raw_map
    return extracted


def resolve_ht_official_map_zero_bundled(
    map_key: str,
    *,
    user_game_dir: str | None,
    cache_dir: str,
    map_url: str = HT_PRIMARY_MAP_URL,
    backup_map_url: str = HT_BACKUP_MAP_URL,
    polluted_mix_sha1s: set[str] | None = None,
    http_get=None,
    installer_url: str | None = None,
    installer_range: tuple[int, int] = (HT_INSTALLER_RANGE_START, HT_INSTALLER_RANGE_END),
    installer_slice_table: dict[str, tuple[int, int, int, int]] | None = None,
) -> tuple[bytes, str]:
    """Reference v2.0 zero-bundled 40-char official map resolver (zero .ipa RA2Assets, zero MIX fallback)."""
    key = (map_key or "").strip().lower()
    if len(key) != 40 or not all(c in "0123456789abcdef" for c in key):
        raise ValueError(f"Expected 40-hex official map key, got {map_key!r}")
    polluted = {h.lower() for h in (polluted_mix_sha1s or set())}

    # 1. User-supplied external game directory (<gameDir>/Map/Official/<key> or <gameDir>/RA2/Map/Official/<key>)
    if user_game_dir:
        for rel_dir in (("Map", "Official"), ("RA2", "Map", "Official")):
            ext_p = os.path.join(user_game_dir, *rel_dir, key)
            if os.path.isfile(ext_p):
                with open(ext_p, "rb") as ef:
                    raw = ef.read()
                if is_valid_ra2_map_ini(raw) and hashlib.sha1(raw).hexdigest().lower() not in polluted:
                    return raw, "user_game_dir"

    # 2. Validated sandbox cache Library/Caches/RA2/HTMaps/<key>.map (self-healing eviction)
    os.makedirs(cache_dir, exist_ok=True)
    cached_p = os.path.join(cache_dir, f"{key}.map")
    if os.path.isfile(cached_p):
        with open(cached_p, "rb") as cf:
            cached_raw = cf.read()
        if is_valid_ra2_map_ini(cached_raw) and hashlib.sha1(cached_raw).hexdigest().lower() not in polluted:
            return cached_raw, "disk_cache"
        try:
            os.remove(cached_p)
        except OSError:
            pass

    # 3. Online CDN <MapURL><key>.7z with mandatory per-file :91 failover (zero Westwood MIX fallback!)
    probed_map_base = probe_ht_cdn_base_url(map_url, backup_map_url, http_get=http_get)
    try:
        arc_raw, used_url = download_with_ht_cdn_failover(
            f"{key}.7z",
            probed_map_base,
            backup_map_url,
            http_get=http_get,
        )
    except Exception as exc:
        # 4. v2.0 On-Demand HTTP 206 Range extraction from htesport.beta.1.0.1.1.exe for the 2 CDN-404 keys
        eff_slices = installer_slice_table or HT_INSTALLER_BUNDLED_MAP_SLICES
        if installer_url and key in eff_slices:
            r_start, r_end = int(installer_range[0]), int(installer_range[1])
            req = urllib.request.Request(
                installer_url,
                headers={"Range": f"bytes={r_start}-{r_end}"},
                method="GET",
            )
            with urllib.request.urlopen(req, timeout=10.0) as resp:
                if resp.status != 206:
                    raise ValueError(f"Expected HTTP 206 Partial Content from {installer_url}, got {resp.status}")
                range_bytes = resp.read()
            extracted_both = extract_ht_bundled_maps_from_zlb_lzma1_range(
                range_bytes,
                slice_table=eff_slices,
            )
            for ext_key, ext_raw in extracted_both.items():
                with open(os.path.join(cache_dir, f"{ext_key}.map"), "wb") as wf:
                    wf.write(ext_raw)
            return extracted_both[key], "installer_http_206_range"
        raise FileNotFoundError(
            f"Official map {key} is unavailable on HTPlatform CDN (HTTP 404). "
            f"Copy RA2/Map/Official/{key} from your PC HTEsport client folder into Documents/RA2/Map/Official/."
        ) from exc

    entries = extract_7z_archive(arc_raw)
    if not entries:
        raise ValueError(f"Empty 7z archive returned for official map {key}")
    raw_map = entries.get(key) or next(iter(entries.values()))
    if not is_valid_ra2_map_ini(raw_map):
        raise ValueError(f"Downloaded official map {key} failed RA2 scenario INI validation")
    with open(cached_p, "wb") as wf:
        wf.write(raw_map)
    return raw_map, used_url


# ---------------------------------------------------------------------------
# 4. Reference Section 5.4 Anti-Jitter Room Directory Coalescer
# ---------------------------------------------------------------------------

class HTRoomDirectoryCoalescer:
    """Reference implementation of Section 5.4 massive room list anti-jitter store."""

    def __init__(self, coalesce_interval_sec: float = 0.5, clock=time.monotonic):
        self.coalesce_interval_sec = coalesce_interval_sec
        self._clock = clock
        self._shards: dict[int, dict[int, dict]] = {}
        self._shard_dtime: dict[int, int] = {}
        self._first_seen_seq: dict[tuple[int, int], int] = {}
        self._next_seq = 1
        self.fake_to_real_room_id: dict[int, int] = {}

        self.only_waiting: bool = True
        self.partition_id: int | None = None
        self.search_text: str = ""
        self.is_frozen: bool = False
        self.pending_buffered_updates_count: int = 0
        self.revision: int = 0

        self._last_emit_at: float = -1e9
        self._dirty_since_emit: bool = False
        self._frozen_base_entries: list[dict] = []
        self.visible_snapshot: dict = self._build_snapshot([])

    def ingest_roomlist_packet(self, packet: dict) -> bool:
        """Ingest decoded r2g_roomlist; returns False if dropped due to stale dtime."""
        shard_id = int(packet.get("roomsvrid", 0))
        dtime = int(packet.get("dtime", 0))
        prev_dtime = self._shard_dtime.get(shard_id, 0)
        if dtime > 0 and prev_dtime > 0 and dtime < prev_dtime:
            return False
        if dtime > 0:
            self._shard_dtime[shard_id] = dtime

        shard_map: dict[int, dict] = {}
        for r in packet.get("rooms", []):
            rid = int(r["roomid"])
            fake = int(r.get("fakeroomid", 0))
            disp_num = fake if fake > 0 else rid
            key = (shard_id, rid)
            if key not in self._first_seen_seq:
                self._first_seen_seq[key] = self._next_seq
                self._next_seq += 1
            self.fake_to_real_room_id[disp_num] = rid
            self.fake_to_real_room_id[rid] = rid
            roomtype = int(r.get("roomtype", 0))
            is_started = bool(roomtype & 0x100)
            is_locked = bool(roomtype & 0x200)
            shard_map[rid] = {
                "id": f"{shard_id}:{rid}",
                "internalRoomId": rid,
                "displayRoomNumber": disp_num,
                "shardId": shard_id,
                "roomName": r.get("roomname", ""),
                "mapName": r.get("mapname", ""),
                "gameMode": int(r.get("gamemode", 0)),
                "categoryCode": roomtype & 0x0F,
                "currentPlayers": int(r.get("playersNum", 1)),
                "maxPlayers": int(r.get("maxPlayersNum", 8)),
                "isPasswordProtected": is_locked,
                "isStarted": is_started,
                "isClassic1006Style": int(r.get("oldstyle", 0)) == 1,
                "firstSeenSeq": self._first_seen_seq[key],
            }
        self._shards[shard_id] = shard_map

        if self.is_frozen:
            self.pending_buffered_updates_count += 1
            self.visible_snapshot = dict(
                self.visible_snapshot,
                isFrozen=True,
                pendingBufferedUpdatesCount=self.pending_buffered_updates_count,
                totalOnlineRoomsCount=self._total_count(),
            )
            return True

        now = self._clock()
        if (now - self._last_emit_at) >= self.coalesce_interval_sec:
            self._emit_from_live(now)
        else:
            self._dirty_since_emit = True
        return True

    def flush_due(self) -> bool:
        if self.is_frozen or not self._dirty_since_emit:
            return False
        now = self._clock()
        if (now - self._last_emit_at) >= self.coalesce_interval_sec:
            self._emit_from_live(now)
            return True
        return False

    def set_frozen(self, frozen: bool) -> dict:
        if frozen and not self.is_frozen:
            self.is_frozen = True
            self._frozen_base_entries = self._collect_all_live()
            self.visible_snapshot = dict(
                self.visible_snapshot,
                isFrozen=True,
                pendingBufferedUpdatesCount=self.pending_buffered_updates_count,
            )
        elif not frozen and self.is_frozen:
            self.is_frozen = False
            self.pending_buffered_updates_count = 0
            self._frozen_base_entries = []
            self._emit_from_live(self._clock())
        return self.visible_snapshot

    def update_query(
        self,
        *,
        only_waiting: bool | None = None,
        partition_id: int | None = -1,
        search_text: str | None = None,
    ) -> dict:
        if only_waiting is not None:
            self.only_waiting = only_waiting
        if partition_id != -1:
            self.partition_id = partition_id
        if search_text is not None:
            self.search_text = search_text
        # Local query filtering is 0ms immediate even when frozen!
        base = self._frozen_base_entries if self.is_frozen else self._collect_all_live()
        self.revision += 1
        self.visible_snapshot = self._build_snapshot(base)
        return self.visible_snapshot

    def resolve_room_number(self, number: int) -> int:
        return self.fake_to_real_room_id.get(int(number), int(number))

    def _collect_all_live(self) -> list[dict]:
        all_items: list[dict] = []
        for shard_id in sorted(self._shards):
            all_items.extend(self._shards[shard_id].values())
        return all_items

    def _total_count(self) -> int:
        return sum(len(m) for m in self._shards.values())

    def _emit_from_live(self, now: float) -> None:
        self._last_emit_at = now
        self._dirty_since_emit = False
        self.revision += 1
        self.visible_snapshot = self._build_snapshot(self._collect_all_live())

    def _build_snapshot(self, source_entries: list[dict]) -> dict:
        q = self.search_text.strip().lower()
        filtered = []
        for item in source_entries:
            if self.only_waiting and item["isStarted"]:
                continue
            if self.partition_id is not None and item["shardId"] != self.partition_id:
                continue
            if q:
                hay = f"{item['displayRoomNumber']} {item['roomName']} {item['mapName']}".lower()
                if q not in hay:
                    continue
            filtered.append(item)
        # Anti-jumping sort: (!isStarted desc -> isStarted asc, firstSeenSeq asc, displayRoomNumber asc)
        filtered.sort(key=lambda r: (r["isStarted"], r["firstSeenSeq"], r["displayRoomNumber"]))
        return {
            "revision": self.revision,
            "rooms": filtered,
            "totalOnlineRoomsCount": self._total_count(),
            "availablePartitions": sorted(self._shards.keys()),
            "isFrozen": self.is_frozen,
            "pendingBufferedUpdatesCount": self.pending_buffered_updates_count,
        }


# ---------------------------------------------------------------------------
# 5. Local CnCNet / RA2OL UDP Tunnel Packet Relay
# ---------------------------------------------------------------------------

class MockUDPTunnelRelay:
    """Lightweight deterministic UDP relay forwarding between virtual player ports."""

    def __init__(self, host: str = "127.0.0.1", port: int = 0):
        self.host = host
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._sock.bind((host, port))
        self.port = self._sock.getsockname()[1]
        self._lock = threading.Lock()
        self._bindings: dict[int, tuple[str, int]] = {}
        self.forwarded_packets = 0
        self._running = True
        self._thread = threading.Thread(target=self._loop, name="MockUDPTunnel", daemon=True)
        self._thread.start()

    def send_roomlist_databytes(self, raw_roomlist: bytes) -> None:
        self.send_return(
            MTYPE_R2G_ROOM_LIST,
            databytes=compress_roomlist_databytes(raw_roomlist),
        )

    def close(self) -> None:
        self._running = False
        try:
            self._sock.close()
        except OSError:
            pass

    def _loop(self) -> None:
        """Forward 4-byte header [sender_vport_u16_le, dest_vport_u16_le, payload...]."""
        while self._running:
            try:
                data, addr = self._sock.recvfrom(4096)
            except OSError:
                break
            if len(data) < 4:
                continue
            src_vport, dst_vport = struct.unpack_from("<HH", data, 0)
            target = None
            with self._lock:
                if src_vport > 0:
                    self._bindings[src_vport] = addr
                target = self._bindings.get(dst_vport)
            if target is not None and len(data) > 4:
                try:
                    self._sock.sendto(data, target)
                    with self._lock:
                        self.forwarded_packets += 1
                except OSError:
                    pass


# ---------------------------------------------------------------------------
# 6. Shared Offline HTPlatform Domain Store & Multi-Gateway TCP Cluster
# ---------------------------------------------------------------------------

@dataclass
class MockAccount:
    uid: int
    username: str
    password: str
    nick: str
    experience: int = 1200
    vip_expire: int = 1924905600
    svip_expire: int = 0
    headimg: int = 3
    extratitle: int = 1
    banned: bool = False
    ban_reason: str = ""
    require_verify: bool = False
    expected_verify_code: str = "8888"
    token: str = ""
    status: int = PRESENCE_OFFLINE
    in_gaming: bool = False
    current_room_id: int = 0
    gateway_id: str = ""
    last_login: int = 1798761600
    friends: set[int] = field(default_factory=set)
    remarks: dict[int, str] = field(default_factory=dict)
    pending_requests_from: set[int] = field(default_factory=set)
    blacklist: set[int] = field(default_factory=set)
    offline_chats: dict[int, list[dict]] = field(default_factory=dict)
    starred_maps: list[dict] = field(default_factory=list)
    mute_remain_match: int = 0
    mute_remain_time: int = 0
    last_room_chat_at: float = -1e9


@dataclass
class MockRoom:
    roomid: int
    fakeroomid: int
    shard_id: int
    host_uid: int
    roomname: str
    password: str
    map_key: str
    mapname: str
    maptype: int
    gamemode: int
    mapmode: int
    roomtype_category: int
    is_public: bool
    is_started: bool
    ares: int
    sideonly: int
    host_ver: int
    exp_limit: int
    oldstyle: int
    mapmaxplayers: int
    params: list[int]
    slots: list[dict]
    announce: str = ""
    kicked_uids: set[int] = field(default_factory=set)
    last_hall_invite_at: float = -1e9
    pending_prelaunch: bool = False

    def roomtype_wire(self) -> int:
        bits = self.roomtype_category & 0x0F
        if self.is_started:
            bits |= 0x100
        if self.password:
            bits |= 0x200
        return bits

    def occupied_count(self) -> int:
        return sum(1 for s in self.slots if int(s.get("occupied", 0)) == SLOT_OCCUPIED_ACTIVE)

    def open_cap(self) -> int:
        closed = sum(
            1
            for s in self.slots
            if int(s.get("occupied", 0)) == SLOT_OCCUPIED_CLOSED or int(s.get("occupied", 0)) < 0
        )
        return max(1, min(self.mapmaxplayers, 8 - closed))

    def effective_mapmode(self) -> int:
        return self.mapmode if self.mapmode > 0 else (self.maptype if self.maptype > 0 else 1)

    def to_summary_dict(self) -> dict:
        return {
            "roomid": self.roomid,
            "roomname": self.roomname,
            "mapname": self.mapname,
            "maptype": self.effective_mapmode(),
            "gamemode": self.gamemode,
            "roomtype": self.roomtype_wire(),
            "playersNum": self.occupied_count(),
            "maxPlayersNum": self.open_cap(),
            "oldstyle": self.oldstyle,
            "fakeroomid": self.fakeroomid,
        }

    def to_roominfo_dict(
        self, *, is_init: bool = False, datatype: int = ROOM_INFO_DATATYPE_FULL
    ) -> dict:
        return {
            "roomid": self.roomid,
            "password": self.password,
            "roomname": self.roomname,
            "gamemode": self.gamemode,
            "roomtype": self.roomtype_wire(),
            "map": self.map_key,
            "mapname": self.mapname,
            "maptype": self.effective_mapmode(),
            "params": list(self.params),
            "players": [dict(s) for s in self.slots],
            "datatype": datatype,
            "isInit": is_init,
            "mapmaxplayers": self.mapmaxplayers,
            "isPublic": self.is_public,
            "isStarted": self.is_started,
            "announce": self.announce,
            "oldstyle": self.oldstyle,
            "fakeroomid": self.fakeroomid,
        }

    def to_slot_delta_dict(self, slot_idx: int) -> dict:
        """Build authentic single-slot _302RoomInfo delta (datatype=0..7, isInit=False, 1 player)."""
        return {
            "roomid": self.roomid,
            "players": [dict(self.slots[slot_idx])],
            "datatype": int(slot_idx),
            "isInit": False,
            "fakeroomid": self.fakeroomid,
        }

    def to_params_delta_dict(self) -> dict:
        """Build authentic params-only _302RoomInfo delta (datatype=21, isInit=False, players=[])."""
        return {
            "roomid": self.roomid,
            "params": list(self.params),
            "players": [],
            "datatype": ROOM_INFO_DATATYPE_PARAMS_ONLY,
            "isInit": False,
            "fakeroomid": self.fakeroomid,
        }

    def to_map_delta_dict(self) -> dict:
        """Build authentic map/mode-only _302RoomInfo delta (datatype=22, isInit=False, players=[])."""
        return {
            "roomid": self.roomid,
            "gamemode": self.gamemode,
            "map": self.map_key,
            "mapname": self.mapname,
            "maptype": self.effective_mapmode(),
            "players": [],
            "params": [],
            "datatype": ROOM_INFO_DATATYPE_MAP_ONLY,
            "isInit": False,
            "mapmaxplayers": self.mapmaxplayers,
            "fakeroomid": self.fakeroomid,
        }


class _GatewayClientConn:
    def __init__(self, gateway: "MockTCPGateway", sock: socket.socket, addr: tuple[str, int]):
        self.gateway = gateway
        self.sock = sock
        self.addr = addr
        self.uid: int = 0
        self.token: str = ""
        self._send_lock = threading.Lock()
        self.closed = False

    def send_return(
        self,
        mtype: int,
        any_type: str = "",
        any_payload: bytes = b"",
        *,
        databytes: bytes = b"",
        extra: int = 0,
    ) -> None:
        if self.closed:
            return
        raw = encode_netbag_return(
            mtype, any_type, any_payload, databytes=databytes, extra=extra
        )
        frame = pack_hpsocket_frame(raw)
        with self._send_lock:
            if self.closed:
                return
            try:
                self.sock.sendall(frame)
            except OSError:
                self.closed = True

    def send_roomlist_databytes(self, raw_roomlist: bytes) -> None:
        self.send_return(
            MTYPE_R2G_ROOM_LIST,
            databytes=compress_roomlist_databytes(raw_roomlist),
        )

    def close(self) -> None:
        self.closed = True
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass


class MockTCPGateway:
    """Single TCP gateway listener accepting HP-Socket framed NetBag streams."""

    def __init__(
        self,
        cluster: "HTPlatformMockCluster",
        gateway_id: str,
        display_name: str,
        host: str = "127.0.0.1",
        port: int = 0,
        simulated_rtt_ms: int = 0,
        default_shard_id: int = 1,
    ):
        self.cluster = cluster
        self.gateway_id = gateway_id
        self.display_name = display_name
        self.host = host
        self.simulated_rtt_ms = simulated_rtt_ms
        self.default_shard_id = default_shard_id

        self._srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._srv.bind((host, port))
        self._srv.listen(64)
        self.port = self._srv.getsockname()[1]
        self._running = True
        self._conns: set[_GatewayClientConn] = set()
        self._lock = threading.Lock()
        self._accept_thread = threading.Thread(
            target=self._accept_loop, name=f"HTMockGW-{gateway_id}", daemon=True
        )
        self._accept_thread.start()

    def send_roomlist_databytes(self, raw_roomlist: bytes) -> None:
        self.send_return(
            MTYPE_R2G_ROOM_LIST,
            databytes=compress_roomlist_databytes(raw_roomlist),
        )

    def close(self) -> None:
        self._running = False
        try:
            self._srv.close()
        except OSError:
            pass
        with self._lock:
            conns = list(self._conns)
            self._conns.clear()
        for c in conns:
            c.close()

    def _accept_loop(self) -> None:
        while self._running:
            try:
                client_sock, addr = self._srv.accept()
            except OSError:
                break
            client_sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn = _GatewayClientConn(self, client_sock, addr)
            with self._lock:
                self._conns.add(conn)
            t = threading.Thread(
                target=self._client_loop, args=(conn,), name=f"HTConn-{addr[1]}", daemon=True
            )
            t.start()

    def _client_loop(self, conn: _GatewayClientConn) -> None:
        decoder = HPSocketFrameStreamDecoder()
        if self.simulated_rtt_ms > 0:
            time.sleep(self.simulated_rtt_ms / 1000.0)
        try:
            self.cluster.send_update_data_greeting(conn)
            while self._running and not conn.closed:
                chunk = conn.sock.recv(16384)
                if not chunk:
                    break
                frames = decoder.feed(chunk)
                for payload in frames:
                    if self.simulated_rtt_ms > 0:
                        time.sleep(self.simulated_rtt_ms / 2000.0)
                    bag = decode_netbag(payload)
                    self.cluster.handle_netbag(conn, bag)
        except (OSError, ValueError):
            pass
        finally:
            self.cluster.on_connection_closed(conn)
            with self._lock:
                self._conns.discard(conn)
            conn.close()


class HTPlatformMockCluster:
    """Complete deterministic offline HTPlatform mock cluster (TCP gateways + HTTP + UDP)."""

    def __init__(
        self,
        host: str = "127.0.0.1",
        primary_tcp_port: int = 0,
        secondary_rtts_ms: tuple[int, ...] = (28, 75),
        http_port: int = 0,
        udp_port: int = 0,
        seed_massive_rooms: int = 48,
        auto_register_unknown_users: bool = True,
        require_prelaunch_handshake: bool = True,
        tunnel_vports: tuple[int, ...] | list[int] | None = None,
        strict_room_is_public_routing: bool = False,
        enforce_room_chat_cooldown: bool = False,
        strict_slot_mutation_unready_only: bool = False,
        emit_signed_int16_vports: bool = False,
    ):
        self.host = host
        self.auto_register_unknown_users = auto_register_unknown_users
        self.require_prelaunch_handshake = require_prelaunch_handshake
        self.tunnel_vports = [int(p) for p in tunnel_vports] if tunnel_vports is not None else None
        self.strict_room_is_public_routing = bool(strict_room_is_public_routing)
        self.enforce_room_chat_cooldown = bool(enforce_room_chat_cooldown)
        self.strict_slot_mutation_unready_only = bool(strict_slot_mutation_unready_only)
        self.emit_signed_int16_vports = bool(emit_signed_int16_vports)
        self.last_tunnel_requests: list[dict] = []
        self.lock = threading.RLock()

        self._dtime_seq = 1000
        self._next_room_id = 20001
        self._next_fake_room_id = 85001
        self._next_uid = 50001
        self._next_token_seq = 1
        self._next_game_id = 7001

        self.accounts_by_uid: dict[int, MockAccount] = {}
        self.accounts_by_username: dict[str, MockAccount] = {}
        self.active_conns_by_uid: dict[int, _GatewayClientConn] = {}
        self.rooms_by_id: dict[int, MockRoom] = {}
        self.fake_to_room_id: dict[int, int] = {}
        self.maps_catalog: dict[str, dict] = {}
        self.cdn_404_official_keys: set[str] = set(HT_BUNDLED_OFFICIAL_MAPS.keys())
        self.update_protocol_version: int = DEFAULT_PROTOCOL_VERSION_INT
        self.update_bundles: dict[str, bytes] = {}
        self.update_files: list[dict] = []
        self.mock_installer_blob: bytes = b""
        self.mock_installer_range: tuple[int, int] = (0, 0)
        self.mock_installer_slices: dict[str, tuple[int, int, int, int]] = {}
        self.qr_tickets: dict[str, dict] = {}

        # Start UDP tunnel relay & HTTP map/control server first so URLs/ports are ready
        self.udp_relay = MockUDPTunnelRelay(host=host, port=udp_port)
        self.http_server, self.http_port = self._start_http_server(host, http_port)
        self.http_base_url = f"http://{host}:{self.http_port}"

        self._seed_maps()
        self._seed_update_packages()
        self._seed_accounts()
        if seed_massive_rooms > 0:
            self._seed_rooms(seed_massive_rooms)

        self.gateways: list[MockTCPGateway] = []
        primary = MockTCPGateway(
            self,
            gateway_id="official-main",
            display_name="Mock Official Main Gateway",
            host=host,
            port=primary_tcp_port,
            simulated_rtt_ms=0,
            default_shard_id=1,
        )
        self.gateways.append(primary)
        for idx, rtt in enumerate(secondary_rtts_ms, start=1):
            gw = MockTCPGateway(
                self,
                gateway_id=f"direct-line-{idx}",
                display_name=f"Mock Direct Line {idx}",
                host=host,
                port=0,
                simulated_rtt_ms=rtt,
                default_shard_id=1 if idx % 2 == 1 else 2,
            )
            self.gateways.append(gw)

    @property
    def primary_tcp_port(self) -> int:
        return self.gateways[0].port

    def endpoints_info(self) -> dict:
        return {
            "ok": True,
            "host": self.host,
            "tcp_port": self.primary_tcp_port,
            "http_port": self.http_port,
            "http_base_url": self.http_base_url,
            "udp_tunnel_port": self.udp_relay.port,
            "gateways": [
                {
                    "id": g.gateway_id,
                    "displayName": g.display_name,
                    "host": g.host,
                    "port": g.port,
                    "simulatedRttMs": g.simulated_rtt_ms,
                    "defaultShardId": g.default_shard_id,
                }
                for g in self.gateways
            ],
            "maps": [
                {
                    "key": k,
                    "sha1": m["sha1"],
                    "title": m["title"],
                    "isOfficial": m["is_official"],
                    "mapUrl": f"{self.http_base_url}/maps/{k}.map",
                    "ra2mpUrl": f"{self.http_base_url}/maps/{k}.ra2mp",
                }
                for k, m in self.maps_catalog.items()
            ],
        }

    def send_roomlist_databytes(self, raw_roomlist: bytes) -> None:
        self.send_return(
            MTYPE_R2G_ROOM_LIST,
            databytes=compress_roomlist_databytes(raw_roomlist),
        )

    def close(self) -> None:
        for gw in self.gateways:
            gw.close()
        try:
            self.http_server.shutdown()
            self.http_server.server_close()
        except OSError:
            pass
        self.udp_relay.close()

    # --- Seeding ---

    def _seed_maps(self) -> None:
        # Official SHA-1 maps (including 2P map) + custom .ra2mp V2/V3/V1 maps (CJK titles via \uXXXX escapes only)
        specs = [
            ("Arctic Circle [8]", 8, True, None, "V2"),
            ("\u51b0\u5929\u96ea\u5730 [8]", 8, True, None, "V2"),
            ("Tour of Egypt [6]", 6, True, None, "V2"),
            ("The Alamo [2]", 2, True, None, "V2"),
            ("Custom Urban Duel [4]", 4, False, "custom_urban_duel", "V2"),
            ("Custom Desert Clash V3 [4]", 4, False, "custom_desert_v3.ra2mp", "V3"),
            ("Custom Plain Arena V1 [2]", 2, False, "custom_plain_v1.ra2mp", "V1"),
        ]
        for title, max_p, is_off, custom_id, ra2mp_ver in specs:
            sha1_hex, raw_map = build_synthetic_map_bytes(title, max_players=max_p)
            key = sha1_hex if is_off else (custom_id or sha1_hex)
            ra2mp = pack_ra2mp_archive(key, raw_map, title, ra2mp_ver=ra2mp_ver)
            entry = {
                "key": key,
                "sha1": sha1_hex,
                "title": title,
                "max_players": max_p,
                "is_official": is_off,
                "ra2mp_ver": ra2mp_ver,
                "map_bytes": raw_map,
                "ra2mp_bytes": ra2mp,
                "sevenzip_bytes": build_7z_archive({key: raw_map}) if is_off else b"",
            }
            self.maps_catalog[key] = entry
            if not is_off:
                # Register both bare stem and explicit .ra2mp key aliases for room/HTTP lookup
                stem = key[:-6] if key.endswith(".ra2mp") else key
                self.maps_catalog[stem] = entry
                self.maps_catalog[f"{stem}.ra2mp"] = entry
            elif key != sha1_hex:
                self.maps_catalog[sha1_hex] = entry

        # Seed compact mock Inno Setup zlb+LZMA1 HTTP 206 Range installer image for the 2 CDN-404 keys
        _, syn_aaaa = build_synthetic_map_bytes("Mock Bundled Alamo [2]", max_players=2)
        _, syn_e953 = build_synthetic_map_bytes("Mock Bundled Ice and Snow [8]", max_players=8)
        pad_prefix = b"INNO_PREFIX_PADDING\r\n" * 64
        off_a0 = len(pad_prefix)
        off_a1 = off_a0 + len(syn_aaaa)
        off_e1 = off_a1 + len(syn_e953)
        zlb_stream = build_zlb_raw_lzma1_installer_slice(
            pad_prefix + syn_aaaa + syn_e953 + b"TAIL",
            dict_size=65536,
        )
        stub_exe_prefix = b"MZ_MOCK_INNO_STUB_" * 32
        r0 = len(stub_exe_prefix)
        r1 = r0 + len(zlb_stream) - 1
        self.mock_installer_blob = stub_exe_prefix + zlb_stream + (b"\x00" * 128)
        self.mock_installer_range = (r0, r1)
        self.mock_installer_slices = {
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa": (
                off_a0,
                off_a1,
                len(syn_aaaa),
                zlib.crc32(syn_aaaa) & 0xFFFFFFFF,
            ),
            "e9536a6edff4dcff7ccb1f2ff94268ee2c5d5bde": (
                off_a1,
                off_e1,
                len(syn_e953),
                zlib.crc32(syn_e953) & 0xFFFFFFFF,
            ),
        }

    def _seed_update_packages(
        self,
        *,
        version: int = DEFAULT_PROTOCOL_VERSION_INT,
        pickbox_down: str = HT_PICKBOX50_DOWN,
        installn_down: str = HT_INSTALLN89_DOWN,
        pickbox_extra_rule: str = "",
        spawner_override_bytes: bytes | None = None,
    ) -> None:
        """Seed authentic .7z mtype=306 UpdateData packages (19-file INI2 PickBox.7z + nested InstallN.7z)."""
        nmap_lines = ["[Maps]"]
        off_idx = 0
        for m in self.maps_catalog.values():
            if m.get("is_official"):
                nmap_lines.append(f"{off_idx}={m['key']}")
                off_idx += 1
        nmap_raw = ("\r\n".join(nmap_lines) + "\r\n").encode("utf-8")

        ini2_entries: dict[str, bytes] = {}
        for fn in HT_INI2_BUNDLE_FILENAMES:
            if fn == "Standard.ini":
                ini2_entries[f"RA2/INI2/{fn}"] = b""
            elif fn == "nmap.ini":
                ini2_entries[f"RA2/INI2/{fn}"] = nmap_raw
            elif fn == "PickBox.ini":
                extra = (pickbox_extra_rule.strip() + "\r\n") if pickbox_extra_rule.strip() else ""
                ini2_entries[f"RA2/INI2/{fn}"] = (
                    f"[General]\r\nCrateMinimum=1\r\nCrateMaximum=20\r\n{extra}"
                ).encode("utf-8")
            elif fn == "Team Alliance.ini":
                ini2_entries[f"RA2/INI2/{fn}"] = b"[MultiplayerDialogSettings]\r\nAlliesAllowed=yes\r\n"
            elif fn == "Allies Allowed.ini":
                ini2_entries[f"RA2/INI2/{fn}"] = b"[MultiplayerDialogSettings]\r\nAlliesAllowed=yes\r\n"
            elif fn == "No_France.ini":
                ini2_entries[f"RA2/INI2/{fn}"] = b"[GAPILE]\r\nTechLevel=11\r\n"
            else:
                sec = fn[:-4].replace(" ", "")
                ini2_entries[f"RA2/INI2/{fn}"] = f"; synthetic {fn}\r\n[{sec}]\r\nEnabled=yes\r\n".encode("utf-8")

        pickbox_raw = ini2_entries["RA2/INI2/PickBox.ini"]
        pickbox_crc = zlib.crc32(pickbox_raw) & 0xFFFFFFFF
        pickbox_7z = build_7z_archive(ini2_entries)

        spawner_raw = (
            spawner_override_bytes
            if spawner_override_bytes is not None
            else b"; synthetic spawner.xdp rules override\r\n[General]\r\nName=RA2HTMockSpawner\r\n"
        )
        nested_installn_dat = build_7z_archive({"spawner.xdp": spawner_raw})
        installn_crc = zlib.crc32(nested_installn_dat) & 0xFFFFFFFF
        installn_7z = build_7z_archive({"RA2/Res/InstallN.dat": nested_installn_dat})

        win_dll_stub = b"MZ_SYNTHETIC_WIN32_STUB_IGNORED_ON_IPAD"
        win_dll_crc = zlib.crc32(win_dll_stub) & 0xFFFFFFFF
        win_dll_7z = build_7z_archive({"RA2/Res/InstallMN2.dat": win_dll_stub})

        opt_avatar = b"PNG_SYNTHETIC_AVATAR_IF_EXIST_ONLY"
        opt_avatar_crc = zlib.crc32(opt_avatar) & 0xFFFFFFFF
        opt_avatar_7z = build_7z_archive({"Res/Headata/0.png": opt_avatar})

        with self.lock:
            self.update_protocol_version = int(version)
            self.update_bundles[pickbox_down] = pickbox_7z
            self.update_bundles[installn_down] = installn_7z
            self.update_bundles["50/InstallMN271.7z"] = win_dll_7z
            self.update_bundles["14/041.7z"] = opt_avatar_7z
            self.update_files = [
                {
                    "Path": "\\Res\\Headata\\0.png",
                    "CRC": opt_avatar_crc,
                    "Down": "14/041.7z",
                    "IfExistThenUpdate": True,
                },
                {
                    "Path": HT_INSTALLN_SENTINEL_PATH,
                    "CRC": installn_crc,
                    "Down": installn_down,
                    "IfExistThenUpdate": False,
                },
                {
                    "Path": HT_PICKBOX_SENTINEL_PATH,
                    "CRC": pickbox_crc,
                    "Down": pickbox_down,
                    "IfExistThenUpdate": False,
                },
                {
                    "Path": "\\RA2\\Res\\InstallMN2.dat",
                    "CRC": win_dll_crc,
                    "Down": "50/InstallMN271.7z",
                    "IfExistThenUpdate": False,
                },
            ]

    def bump_pickbox_update(
        self,
        *,
        version: int = 51,
        pickbox_down: str = "31/PickBox51.7z",
        pickbox_extra_rule: str = "CrateRegen=3",
        spawner_override_bytes: bytes | None = None,
        installn_down: str = HT_INSTALLN89_DOWN,
    ) -> dict:
        """Simulate a live server hotfix rotating PickBox50.7z -> PickBox51.7z (and optional InstallN)."""
        self._seed_update_packages(
            version=version,
            pickbox_down=pickbox_down,
            installn_down=installn_down,
            pickbox_extra_rule=pickbox_extra_rule,
            spawner_override_bytes=spawner_override_bytes,
        )
        return decode_update_data(self._build_update_data_payload())

    def _seed_accounts(self) -> None:
        # Pure synthetic test accounts; zero real credentials.
        seeded = [
            MockAccount(
                uid=10001,
                username="commander_alpha",
                password="mock-alpha-password",
                nick="\u6307\u6325\u5b98Alpha",
                experience=2500,
                friends={10002, 10003},
                remarks={10002: "\u961f\u53cbB"},
            ),
            MockAccount(
                uid=10002,
                username="commander_bravo",
                password="mock-bravo-password",
                nick="\u6307\u6325\u5b98Bravo",
                experience=1800,
                friends={10001},
                offline_chats={
                    10001: [{"senddate": 1798760000, "chatdata": "Offline ping from Alpha"}]
                },
            ),
            MockAccount(
                uid=10003,
                username="commander_charlie",
                password="mock-charlie-password",
                nick="CharlieYR",
                experience=400,
                friends={10001},
            ),
            MockAccount(
                uid=10004,
                username="newbie_nonick",
                password="mock-newbie-password",
                nick="",
                experience=0,
            ),
            MockAccount(
                uid=10005,
                username="banned_tester",
                password="mock-banned-password",
                nick="BannedTester",
                banned=True,
                ban_reason="Account suspended in mock test fixture",
            ),
            MockAccount(
                uid=10006,
                username="verify_tester",
                password="mock-verify-password",
                nick="VerifyTester",
                require_verify=True,
                expected_verify_code="8888",
            ),
        ]
        for acc in seeded:
            self.accounts_by_uid[acc.uid] = acc
            self.accounts_by_username[acc.username] = acc

    def _seed_rooms(self, count: int) -> None:
        official_keys = [k for k, m in self.maps_catalog.items() if m["is_official"]]
        for i in range(count):
            rid = self._next_room_id
            self._next_room_id += 1
            fake_id = self._next_fake_room_id
            self._next_fake_room_id += 1
            shard_id = 1 if (i % 3 != 2) else 2
            m_info = self.maps_catalog[official_keys[i % len(official_keys)]]
            is_started = (i % 4 == 1)
            is_public = (i != count - 1)  # Last seeded room is unlisted private room!
            pwd = "secret" if (i % 7 == 6 or not is_public) else ""
            title = (
                f"\u9e3f\u56fe\u5bf9\u6218 #{fake_id}"
                if (i % 2 == 0)
                else f"YR Skirmish Hall {fake_id}"
            )
            max_occ = m_info["max_players"] if is_started else max(1, m_info["max_players"] - 1)
            occupied_n = min(max_occ, 1 + (i % 6))
            slots = self._make_empty_slots(player_open=m_info["max_players"])
            for s_idx in range(occupied_n):
                slots[s_idx]["uid"] = 90000 + i * 10 + s_idx
                slots[s_idx]["nick"] = f"BotHost{s_idx + 1}"
                slots[s_idx]["occupied"] = SLOT_OCCUPIED_ACTIVE
                slots[s_idx]["isai"] = SLOT_ISAI_HUMAN_OR_NONE
                slots[s_idx]["isready"] = 1
                slots[s_idx]["side"] = s_idx % 10
                slots[s_idx]["color"] = s_idx % 8
                slots[s_idx]["extraint"] = 1 if s_idx == 0 else 0
            seeded_engine_mode = (
                HT_ENGINE_MODE_RA2_CLASSIC,
                HT_ENGINE_MODE_YR,
                HT_ENGINE_MODE_YR,
                HT_ENGINE_MODE_GONGHUI,
            )[i % 4]
            seeded_ruleset_mode = (1, 9, 1, 11, 7, 1, 4, 8, 1)[i % 9]
            room = MockRoom(
                roomid=rid,
                fakeroomid=fake_id,
                shard_id=shard_id,
                host_uid=slots[0]["uid"],
                roomname=title,
                password=pwd,
                map_key=m_info["key"],
                mapname=m_info["title"],
                maptype=seeded_ruleset_mode,
                gamemode=seeded_engine_mode,
                mapmode=seeded_ruleset_mode,
                roomtype_category=i % 4,
                is_public=is_public,
                is_started=is_started,
                ares=0,
                sideonly=0,
                host_ver=DEFAULT_PROTOCOL_VERSION_INT,
                exp_limit=1000 if (i % 11 == 10) else 0,
                oldstyle=1 if (i % 5 == 0) else 0,
                mapmaxplayers=m_info["max_players"],
                params=list(DEFAULT_PARAMS_29),
                slots=slots,
            )
            self.rooms_by_id[rid] = room
            self.fake_to_room_id[fake_id] = rid

    @staticmethod
    def _make_empty_slots(player_open: int = 8) -> list[dict]:
        """Build 8 slots matching live HTPlatform defaults (occupied=0/2, isai=-1, side/color/loc=20)."""
        open_n = max(1, min(8, int(player_open)))
        slots = []
        for idx in range(8):
            slots.append({
                "uid": 0,
                "nick": "",
                "delay": 0,
                "card": "",
                "side": SIDE_RANDOM_ALL,
                "color": COLOR_RANDOM,
                "location": LOCATION_RANDOM,
                "team": 0,
                "isready": 0,
                "isai": SLOT_ISAI_HUMAN_OR_NONE,
                "occupied": SLOT_OCCUPIED_OPEN if idx < open_n else SLOT_OCCUPIED_CLOSED,
                "head": 0,
                "extratitle": 0,
                "extraint": 0,
                "headbadge": 0,
                "warning": "",
                "recentGameID": [],
                "ip": 0,
                "ouid": 0,
                "acco": "",
            })
        return slots

    # --- High-Frequency Burst & Test Control Helpers ---

    def next_dtime(self) -> int:
        with self.lock:
            self._dtime_seq += 1
            return self._dtime_seq

    def trigger_roomlist_burst(self, ticks: int = 5, interval_ms: int = 10, shard_id: int = 1) -> int:
        """Emit rapid _304RoomList updates mutating volatile player counts for stress tests."""
        emitted = 0
        for step in range(ticks):
            with self.lock:
                shard_rooms = [
                    r for r in self.rooms_by_id.values()
                    if r.shard_id == shard_id and r.is_public
                ]
                for idx, room in enumerate(shard_rooms[:12]):
                    # Toggle slot 1 occupied/open on non-human bot rooms to simulate player churn
                    if room.host_uid >= 90000 and len(room.slots) > 1:
                        toggle = ((step + idx) % 2 == 0)
                        room.slots[1]["occupied"] = 1 if toggle else 0
                        room.slots[1]["uid"] = (99000 + idx) if toggle else 0
                        room.slots[1]["nick"] = f"Churn{idx}" if toggle else ""
                dtime = self.next_dtime()
                payload = encode_r2g_roomlist(
                    [r.to_summary_dict() for r in shard_rooms],
                    roomsvrid=shard_id,
                    dtime=dtime,
                )
                conns = list(self.active_conns_by_uid.values())
            for c in conns:
                c.send_roomlist_databytes(payload)
            emitted += 1
            if interval_ms > 0 and step + 1 < ticks:
                time.sleep(interval_ms / 1000.0)
        return emitted

    def push_custom_roomlist(self, uid: int, rooms: list[dict], shard_id: int, dtime: int) -> bool:
        with self.lock:
            conn = self.active_conns_by_uid.get(uid)
        if not conn:
            return False
        payload = encode_r2g_roomlist(rooms, roomsvrid=shard_id, dtime=dtime)
        conn.send_roomlist_databytes(payload)
        return True

    def push_room_delta(
        self,
        room_id_or_fake: int,
        datatype: int,
        *,
        slot_index: int = 0,
        delay_ms: int | None = None,
    ) -> int:
        """Emit an authentic isInit=False _302RoomInfo packet (datatype=0..7, 20, 21, or 22) to room peers."""
        with self.lock:
            real_id = self.fake_to_room_id.get(int(room_id_or_fake), int(room_id_or_fake))
            room = self.rooms_by_id.get(real_id)
            if room is None:
                return 0
            dt = int(datatype)
            if ROOM_INFO_DATATYPE_SLOT_MIN <= dt <= ROOM_INFO_DATATYPE_SLOT_MAX:
                if delay_ms is not None:
                    room.slots[dt]["delay"] = int(delay_ms)
                info_dict = room.to_slot_delta_dict(dt)
            elif dt == ROOM_INFO_DATATYPE_PARAMS_ONLY:
                info_dict = room.to_params_delta_dict()
            elif dt == ROOM_INFO_DATATYPE_MAP_ONLY:
                info_dict = room.to_map_delta_dict()
            else:
                if delay_ms is not None and 0 <= slot_index < 8:
                    room.slots[slot_index]["delay"] = int(delay_ms)
                info_dict = room.to_roominfo_dict(is_init=False, datatype=ROOM_INFO_DATATYPE_FULL)
            pkt = encode_r2g_roominfo(info_dict)
            peers = self._room_peer_conns(room)
        for pc in peers:
            pc.send_return(MTYPE_R2G_ROOM_INFO, "r2g_roominfo", pkt)
        return len(peers)

    def push_room_system_chat(self, room_id_or_fake: int, notice_text: str) -> int:
        """Broadcast an in-room system chat notice (mtype=303, eventid=16, eventtext2='' -> isSystem)."""
        with self.lock:
            real_id = self.fake_to_room_id.get(int(room_id_or_fake), int(room_id_or_fake))
            room = self.rooms_by_id.get(real_id)
            if room is None:
                return 0
            evt = encode_r2g_roomevent(ROOM_EVENT_CHAT, eventtext=notice_text, eventtext2="")
            peers = self._room_peer_conns(room)
        for pc in peers:
            pc.send_return(MTYPE_R2G_ROOM_EVENT, "r2g_roomevent", evt)
        return len(peers)

    # --- Connection Lifecycle & NetBag Dispatch ---

    def on_connection_closed(self, conn: _GatewayClientConn) -> None:
        with self.lock:
            if conn.uid and self.active_conns_by_uid.get(conn.uid) is conn:
                del self.active_conns_by_uid[conn.uid]
                # Note: Do NOT wipe acc.token on transient TCP drop so key=21 fast re-bind works!

    def handle_netbag(self, conn: _GatewayClientConn, bag: dict) -> None:
        mtype = bag["mtype"]
        any_bytes = bag["any_bytes"]

        if mtype == MTYPE_C2G_PRELOGIN_OP:
            self._handle_prelogin_op(conn, decode_c2g_change_param(any_bytes))
            return
        if mtype == MTYPE_C2G_LOGIN:
            self._handle_login(
                conn,
                decode_c2g_login(any_bytes),
                clientver=bag.get("clientver", ""),
            )
            return
        if mtype == MTYPE_C2G_GLOBAL_OP:
            cp = decode_c2g_change_param(any_bytes)
            if cp["key"] == GLOBAL_KEY_RECONNECT_REBIND:
                self._handle_reconnect_rebind(conn, cp)
                return

        # All remaining opcodes require an authenticated session
        acc = self._authenticate_bag(conn, bag)
        if acc is None:
            err = encode_g2c_generic_return(401, "Unauthorized or expired token")
            conn.send_return(MTYPE_G2C_GENERIC_RETURN, "g2c_genericreturn_class", err)
            return

        if mtype == MTYPE_C2G_STATUS_CHANGED:
            self._handle_status_changed(acc, decode_c2g_status_changed(any_bytes))
        elif mtype == MTYPE_C2G_NOTIFY_MESSAGE:
            self._handle_notify_message(conn, acc, decode_c2g_notify_message(any_bytes))
        elif mtype == MTYPE_C2G_CREATE_ROOM:
            self._handle_create_room(conn, acc, decode_c2g_create_room(any_bytes))
        elif mtype == MTYPE_C2G_JOIN_ROOM:
            self._handle_join_room(conn, acc, decode_c2g_join_room(any_bytes))
        elif mtype == MTYPE_C2G_CHANGE_PARAM_ROOM:
            self._handle_room_mutation(conn, acc, decode_c2g_change_param(any_bytes))
        elif mtype == MTYPE_C2G_GLOBAL_OP:
            self._handle_global_op(conn, acc, decode_c2g_change_param(any_bytes))
        elif mtype == MTYPE_C2G_FRIEND_OP:
            self._handle_friend_op(conn, acc, decode_c2g_change_param(any_bytes))
        elif mtype == MTYPE_C2G_MAP_RECORD_OP:
            self._handle_map_op(conn, acc)
        elif mtype == MTYPE_C2G_PROFILE_OP:
            self._handle_profile_op(conn, acc)

    def _authenticate_bag(self, conn: _GatewayClientConn, bag: dict) -> MockAccount | None:
        with self.lock:
            uid = conn.uid or int(bag.get("uid", 0))
            acc = self.accounts_by_uid.get(uid)
            if acc is None or not acc.token:
                return None
            bag_tok = bag.get("token_str", "")
            if conn.uid == uid and (not bag_tok or bag_tok == acc.token):
                return acc
            if bag_tok and bag_tok == acc.token:
                conn.uid = uid
                conn.token = acc.token
                self.active_conns_by_uid[uid] = conn
                return acc
            return None

    def _build_update_data_payload(self) -> bytes:
        with self.lock:
            ver = self.update_protocol_version
            files = list(self.update_files)
        return encode_update_data({
            "Version": ver,
            "VerText": "1",
            "DownloadURL": f"{self.http_base_url}/update/",
            "MapURL": f"{self.http_base_url}/maps/",
            "Files": files,
            "MainexeDown": f"{ver}/HTEsport.Client17.7z",
        })

    def send_update_data_greeting(self, conn: _GatewayClientConn) -> None:
        conn.send_return(MTYPE_G2C_UPDATE_DATA, "UpdateData", self._build_update_data_payload())

    @staticmethod
    def _validate_clientver(clientver: str) -> str | None:
        raw_ver = (clientver or "").strip()
        if not CLIENTVER_INT_RE.match(raw_ver):
            return "Invalid clientver format: expected integer string >= 50"
        if int(raw_ver) < DEFAULT_PROTOCOL_VERSION_INT:
            return f"Outdated clientver {raw_ver}: expected >= {DEFAULT_PROTOCOL_VERSION_INT}"
        return None

    def _handle_prelogin_op(self, conn: _GatewayClientConn, cp: dict) -> None:
        # If valstr is non-empty, client is checking nickname availability (mtype=110, key=1)
        if cp["key"] == 1 and cp["valstr"]:
            candidate = cp["valstr"].strip()
            with self.lock:
                taken = any(
                    a.nick.lower() == candidate.lower()
                    for a in self.accounts_by_uid.values()
                    if a.nick
                )
            rc = 1 if taken else 0
            msg = "Nickname already taken" if taken else "Nickname available"
            conn.send_return(
                MTYPE_G2C_GENERIC_RETURN,
                "g2c_genericreturn_class",
                encode_g2c_generic_return(rc, msg, flag=1),
            )
            return

        self.send_update_data_greeting(conn)

    def _handle_login(
        self,
        conn: _GatewayClientConn,
        req: dict,
        *,
        clientver: str = DEFAULT_CLIENT_VER,
    ) -> None:
        ver_err = self._validate_clientver(clientver)
        if ver_err is not None:
            payload = encode_g2c_login_return({
                "loginres": LOGIN_RES_PASSWORD_ERROR,
                "restext": ver_err,
            })
            conn.send_return(MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", payload)
            return

        username = req["username"].strip()
        password = req["password"]
        verify = req["verifycode"].strip()
        machinecode = req["machinecode"].strip()

        if not machinecode:
            payload = encode_g2c_login_return({
                "loginres": LOGIN_RES_PASSWORD_ERROR,
                "restext": "Missing machinecode in c2g_Login",
            })
            conn.send_return(MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", payload)
            return

        if not LOWER_MD5_HEX_RE.match(password):
            payload = encode_g2c_login_return({
                "loginres": LOGIN_RES_PASSWORD_ERROR,
                "restext": "Invalid password format: expected 32-char lowercase MD5 hex",
            })
            conn.send_return(MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", payload)
            return

        with self.lock:
            acc = self.accounts_by_username.get(username)
            if acc is None and self.auto_register_unknown_users and username and password:
                uid = self._next_uid
                self._next_uid += 1
                acc = MockAccount(
                    uid=uid,
                    username=username,
                    password=password,
                    nick=username,
                    experience=1500,
                )
                self.accounts_by_uid[uid] = acc
                self.accounts_by_username[username] = acc

            expected_md5 = (
                acc.password
                if (acc is not None and LOWER_MD5_HEX_RE.match(acc.password))
                else (md5_password_hex(acc.password) if acc is not None else "")
            )
            if acc is None:
                payload = encode_g2c_login_return({
                    "loginres": LOGIN_RES_PASSWORD_ERROR,
                    "restext": "\u8d26\u53f7\u4e0d\u5b58\u5728",
                })
                conn.send_return(MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", payload)
                return

            if expected_md5 != password:
                # Authentic 12-byte UTF-8 \u5bc6\u7801\u9519\u8bef (e5 af 86 e7 a0 81 e9 94 99 e8 af af) emitted by live server
                payload = encode_g2c_login_return({
                    "loginres": LOGIN_RES_PASSWORD_ERROR,
                    "restext": "\u5bc6\u7801\u9519\u8bef",
                })
                conn.send_return(MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", payload)
                return

            if acc.banned:
                payload = encode_g2c_login_return({
                    "loginres": LOGIN_RES_BANNED,
                    "restext": acc.ban_reason or "Account banned",
                })
                conn.send_return(MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", payload)
                return

            if acc.require_verify and verify != acc.expected_verify_code:
                payload = encode_g2c_login_return({
                    "loginres": LOGIN_RES_NEED_VERIFY,
                    "restext": "Verification code required",
                })
                conn.send_return(MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", payload)
                return

            tok = f"mock-tok-{acc.uid}-{self._next_token_seq}"
            self._next_token_seq += 1
            acc.token = tok
            acc.gateway_id = conn.gateway.gateway_id
            acc.last_login = int(time.time())
            acc.status = PRESENCE_IN_LOBBY
            acc.in_gaming = False

            prev_conn = self.active_conns_by_uid.get(acc.uid)
            if prev_conn is not None and prev_conn is not conn:
                prev_conn.close()
            conn.uid = acc.uid
            conn.token = tok
            self.active_conns_by_uid[acc.uid] = conn

            dyn_dict = {
                "VoiceIP": self.host,
                "VoicePort": 0,
                "VoiceVer": 1,
                "DownHead": f"{self.http_base_url}/avatars/",
                "JSON": json.dumps({
                    "mapBaseURL": f"{self.http_base_url}/maps/",
                    "gatewayId": conn.gateway.gateway_id,
                }).encode("utf-8"),
            }
            need_nick_extra = 2 if not acc.nick else 0
            login_payload = encode_g2c_login_return({
                "loginres": LOGIN_RES_SUCCESS,
                "restext": "OK",
                "token": tok,
                "uid": acc.uid,
                "vipexpire": acc.vip_expire,
                "svipexpire": acc.svip_expire,
                "experience": acc.experience,
                "nick": acc.nick,
                "headimg": acc.headimg,
                "extratitle": acc.extratitle,
                "DynamicData": dyn_dict,
            })

        conn.send_return(
            MTYPE_G2C_LOGIN_RETURN, "g2c_LoginReturn", login_payload, extra=need_nick_extra
        )
        if acc.nick:
            self._hydrate_post_login(conn, acc)

    def _hydrate_post_login(self, conn: _GatewayClientConn, acc: MockAccount) -> None:
        self._push_friend_roster(conn, acc)
        self._push_all_shards_roomlist(conn)
        self._broadcast_presence_to_friends(acc)

    def _handle_reconnect_rebind(self, conn: _GatewayClientConn, cp: dict) -> None:
        uid = int(cp["valint1"])
        tok = cp["valstr"]
        with self.lock:
            acc = self.accounts_by_uid.get(uid)
            if acc is None or not acc.token or acc.token != tok:
                conn.send_return(
                    MTYPE_G2C_GENERIC_RETURN,
                    "g2c_genericreturn_class",
                    encode_g2c_generic_return(401, "Reconnect token invalid", flag=21),
                )
                return
            prev_conn = self.active_conns_by_uid.get(uid)
            if prev_conn is not None and prev_conn is not conn:
                prev_conn.close()
            conn.uid = uid
            conn.token = tok
            acc.gateway_id = conn.gateway.gateway_id
            if acc.status == PRESENCE_OFFLINE:
                acc.status = PRESENCE_IN_ROOM if acc.current_room_id else PRESENCE_IN_LOBBY
            self.active_conns_by_uid[uid] = conn
            active_room = self.rooms_by_id.get(acc.current_room_id) if acc.current_room_id else None

        conn.send_return(
            MTYPE_G2C_GENERIC_RETURN,
            "g2c_genericreturn_class",
            encode_g2c_generic_return(0, "Reconnect succeeded", flag=21),
        )
        self._push_friend_roster(conn, acc)
        self._push_all_shards_roomlist(conn)
        if active_room is not None:
            conn.send_return(
                MTYPE_R2G_ROOM_INFO,
                "r2g_roominfo",
                encode_r2g_roominfo(active_room.to_roominfo_dict(is_init=True)),
            )
        self._broadcast_presence_to_friends(acc)

    def _handle_status_changed(self, acc: MockAccount, st: dict) -> None:
        with self.lock:
            acc.status = int(st["status"])
            acc.in_gaming = bool(st["inGaming"])
            if int(st["roomid"]) >= 0:
                acc.current_room_id = int(st["roomid"])
            if acc.in_gaming and acc.status == PRESENCE_IN_ROOM:
                effective_status = PRESENCE_IN_GAME
            else:
                effective_status = acc.status
        self._broadcast_presence_to_friends(acc, status_override=effective_status)

    def _handle_global_op(self, conn: _GatewayClientConn, acc: MockAccount, cp: dict) -> None:
        key = cp["key"]
        if key == GLOBAL_KEY_SET_NICK:
            new_nick = cp["valstr"].strip()
            if not new_nick or " " in new_nick:
                conn.send_return(
                    MTYPE_G2C_GENERIC_RETURN,
                    "g2c_genericreturn_class",
                    encode_g2c_generic_return(1, "Invalid nickname", flag=1),
                )
                return
            with self.lock:
                taken = any(
                    a.uid != acc.uid and a.nick.lower() == new_nick.lower()
                    for a in self.accounts_by_uid.values()
                    if a.nick
                )
                if taken:
                    conn.send_return(
                        MTYPE_G2C_GENERIC_RETURN,
                        "g2c_genericreturn_class",
                        encode_g2c_generic_return(2, "Nickname already exists", flag=1),
                    )
                    return
                was_empty = not acc.nick
                acc.nick = new_nick
            conn.send_return(
                MTYPE_G2C_GENERIC_RETURN,
                "g2c_genericreturn_class",
                encode_g2c_generic_return(0, new_nick, flag=1),
            )
            if was_empty:
                self._hydrate_post_login(conn, acc)

        elif key == GLOBAL_KEY_CHECK_ROOM_NAME:
            rname = cp["valstr"].strip()
            bad = (not rname) or ("forbidden" in rname.lower())
            conn.send_return(
                MTYPE_G2C_GENERIC_RETURN,
                "g2c_genericreturn_class",
                encode_g2c_generic_return(1 if bad else 0, "Invalid" if bad else "OK", flag=17),
            )

        elif key == GLOBAL_KEY_HALL_INVITE:
            self._handle_hall_broadcast_invite(conn, acc)

        elif key == GLOBAL_KEY_LOGOUT:
            if acc.current_room_id:
                self._leave_room(acc)
            with self.lock:
                acc.status = PRESENCE_OFFLINE
                acc.in_gaming = False
                if self.active_conns_by_uid.get(acc.uid) is conn:
                    del self.active_conns_by_uid[acc.uid]
                conn.uid = 0
            self._broadcast_presence_to_friends(acc, status_override=PRESENCE_OFFLINE)

    # --- Room Directory & 8-Slot Room Lifecycle ---

    def _push_all_shards_roomlist(self, conn: _GatewayClientConn) -> None:
        with self.lock:
            shards: dict[int, list[dict]] = {}
            for r in self.rooms_by_id.values():
                if r.is_public:
                    shards.setdefault(r.shard_id, []).append(r.to_summary_dict())
            if not shards:
                shards[conn.gateway.default_shard_id] = []
            packets = [
                encode_r2g_roomlist(rlist, roomsvrid=sid, dtime=self.next_dtime())
                for sid, rlist in sorted(shards.items())
            ]
        for pkt in packets:
            conn.send_roomlist_databytes(pkt)

    def _broadcast_shard_roomlist(self, shard_id: int) -> None:
        with self.lock:
            rlist = [
                r.to_summary_dict()
                for r in self.rooms_by_id.values()
                if r.shard_id == shard_id and r.is_public
            ]
            pkt = encode_r2g_roomlist(rlist, roomsvrid=shard_id, dtime=self.next_dtime())
            conns = [
                c for uid, c in self.active_conns_by_uid.items()
                if self.accounts_by_uid[uid].current_room_id == 0
            ]
        for c in conns:
            c.send_roomlist_databytes(pkt)

    def _handle_notify_message(
        self, conn: _GatewayClientConn, acc: MockAccount, msg: dict
    ) -> None:
        if msg["datatype"] == 0:
            self._push_all_shards_roomlist(conn)
        elif msg["datatype"] == 1:
            self._leave_room(acc)

    def _handle_create_room(
        self, conn: _GatewayClientConn, acc: MockAccount, req: dict
    ) -> None:
        roomname = req["roomname"].strip() or f"{acc.nick}'s Room"
        map_key = req["map"].strip()
        with self.lock:
            if acc.current_room_id and acc.current_room_id in self.rooms_by_id:
                self._leave_room(acc)
            map_meta = self.maps_catalog.get(map_key)
            if map_meta is None:
                # Register ad-hoc map metadata for tests creating rooms with custom SHA-1s
                sha1_hex, raw_map = build_synthetic_map_bytes(map_key or "Test Map [8]", 8)
                if not map_key:
                    map_key = sha1_hex
                map_meta = {
                    "key": map_key,
                    "sha1": sha1_hex,
                    "title": map_key,
                    "max_players": 8,
                    "is_official": True,
                    "map_bytes": raw_map,
                    "ra2mp_bytes": pack_ra2mp_archive(map_key, raw_map, map_key),
                }
                self.maps_catalog[map_key] = map_meta

            if not map_meta["is_official"] and acc.vip_expire <= 0:
                conn.send_return(
                    MTYPE_G2C_GENERIC_RETURN,
                    "g2c_genericreturn_class",
                    encode_g2c_generic_return(
                        1, "Custom maps require VIP membership", flag=0
                    ),
                )
                return

            rid = self._next_room_id
            self._next_room_id += 1
            fake_id = self._next_fake_room_id
            self._next_fake_room_id += 1
            max_p = map_meta["max_players"]
            req_open = int(req["playerOpen"]) if int(req["playerOpen"]) > 0 else max_p
            open_n = max(1, min(max_p, req_open))
            slots = self._make_empty_slots(player_open=open_n)
            slots[0].update({
                "uid": acc.uid,
                "nick": acc.nick,
                "delay": req["delay"] or 10,
                "side": SIDE_RANDOM_ALL,
                "color": COLOR_RANDOM,
                "location": LOCATION_RANDOM,
                "team": 0,
                "isready": 1,
                "isai": SLOT_ISAI_HUMAN_OR_NONE,
                "occupied": SLOT_OCCUPIED_ACTIVE,
                "head": acc.headimg,
                "extratitle": acc.extratitle,
                "extraint": 1,
            })
            params = list(req["params"]) if req["params"] else list(DEFAULT_PARAMS_29)
            while len(params) < 29:
                params.append(DEFAULT_PARAMS_29[len(params)])

            eff_gamemode = int(req["gamemode"]) if int(req["gamemode"]) > 0 else HT_ENGINE_MODE_YR
            eff_mapmode = int(req["mapmode"]) if int(req["mapmode"]) > 0 else 1
            room = MockRoom(
                roomid=rid,
                fakeroomid=fake_id,
                shard_id=conn.gateway.default_shard_id,
                host_uid=acc.uid,
                roomname=roomname,
                password=req["password"],
                map_key=map_key,
                mapname=map_meta["title"],
                maptype=eff_mapmode,
                gamemode=eff_gamemode,
                mapmode=eff_mapmode,
                roomtype_category=req["roomtype"] & 0x0F,
                is_public=bool(req["ispublic"]),
                is_started=False,
                ares=req["ares"],
                sideonly=req["sideonly"],
                host_ver=req["HostVer"] or DEFAULT_PROTOCOL_VERSION_INT,
                exp_limit=req["expLimit"],
                oldstyle=req["oldstyle"],
                mapmaxplayers=max_p,
                params=params,
                slots=slots,
            )
            self.rooms_by_id[rid] = room
            self.fake_to_room_id[fake_id] = rid
            acc.current_room_id = rid
            acc.status = PRESENCE_IN_ROOM
            info_payload = encode_r2g_roominfo(
                room.to_roominfo_dict(is_init=True, datatype=ROOM_INFO_DATATYPE_FULL)
            )

        conn.send_return(MTYPE_R2G_ROOM_INFO, "r2g_roominfo", info_payload)
        self._broadcast_presence_to_friends(acc)
        if room.is_public:
            self._broadcast_shard_roomlist(room.shard_id)

    def _handle_join_room(
        self, conn: _GatewayClientConn, acc: MockAccount, req: dict
    ) -> None:
        requested_id = int(req["roomID"])
        with self.lock:
            real_id = self.fake_to_room_id.get(requested_id, requested_id)
            room = self.rooms_by_id.get(real_id)
            if room is None:
                conn.send_return(
                    MTYPE_R2G_ROOM_EVENT,
                    "r2g_roomevent",
                    encode_r2g_roomevent(ROOM_EVENT_NOT_FOUND, eventtext="Room does not exist"),
                )
                return
            if acc.uid in room.kicked_uids or (
                room.host_uid in self.accounts_by_uid
                and acc.uid in self.accounts_by_uid[room.host_uid].blacklist
            ):
                conn.send_return(
                    MTYPE_R2G_ROOM_EVENT,
                    "r2g_roomevent",
                    encode_r2g_roomevent(
                        ROOM_EVENT_BLACKLISTED_OR_KICKED,
                        eventtext="Kicked or blacklisted by room host",
                    ),
                )
                return
            if room.exp_limit > 0 and acc.experience < room.exp_limit:
                conn.send_return(
                    MTYPE_R2G_ROOM_EVENT,
                    "r2g_roomevent",
                    encode_r2g_roomevent(ROOM_EVENT_EXP_LIMIT, eventtext="EXP below room limit"),
                )
                return
            if room.password and req["password"] != room.password:
                conn.send_return(
                    MTYPE_R2G_ROOM_EVENT,
                    "r2g_roomevent",
                    encode_r2g_roomevent(ROOM_EVENT_WRONG_PASSWORD, eventtext="Wrong password"),
                )
                return
            if room.is_started:
                conn.send_return(
                    MTYPE_R2G_ROOM_EVENT,
                    "r2g_roomevent",
                    encode_r2g_roomevent(
                        ROOM_EVENT_FULL_OR_STARTED, eventtext="Room already started"
                    ),
                )
                return
            open_slot = None
            for idx, s in enumerate(room.slots):
                if int(s["occupied"]) == SLOT_OCCUPIED_OPEN:
                    open_slot = idx
                    break
            if open_slot is None:
                conn.send_return(
                    MTYPE_R2G_ROOM_EVENT,
                    "r2g_roomevent",
                    encode_r2g_roomevent(ROOM_EVENT_FULL_OR_STARTED, eventtext="Room is full"),
                )
                return

            if acc.current_room_id and acc.current_room_id != room.roomid:
                self._leave_room(acc)

            room.slots[open_slot].update({
                "uid": acc.uid,
                "nick": acc.nick,
                "delay": req["delay"] or 18,
                "side": SIDE_RANDOM_ALL,
                "color": COLOR_RANDOM,
                "location": LOCATION_RANDOM,
                "team": 0,
                "isready": 0,
                "isai": SLOT_ISAI_HUMAN_OR_NONE,
                "occupied": SLOT_OCCUPIED_ACTIVE,
                "head": acc.headimg,
                "extratitle": acc.extratitle,
                "extraint": 0,
            })
            acc.current_room_id = room.roomid
            acc.status = PRESENCE_IN_ROOM
            joiner_info = encode_r2g_roominfo(
                room.to_roominfo_dict(is_init=True, datatype=ROOM_INFO_DATATYPE_FULL)
            )
            # Authentic live server push: existing peers receive single-slot delta (datatype = open_slot)!
            peer_info = encode_r2g_roominfo(room.to_slot_delta_dict(open_slot))
            peer_conns = self._room_peer_conns(room, exclude_uid=acc.uid)

        conn.send_return(MTYPE_R2G_ROOM_INFO, "r2g_roominfo", joiner_info)
        for pc in peer_conns:
            pc.send_return(MTYPE_R2G_ROOM_INFO, "r2g_roominfo", peer_info)
        self._broadcast_presence_to_friends(acc)
        if room.is_public:
            self._broadcast_shard_roomlist(room.shard_id)

    def _leave_room(self, acc: MockAccount) -> None:
        with self.lock:
            rid = acc.current_room_id
            acc.current_room_id = 0
            if acc.status != PRESENCE_OFFLINE:
                acc.status = PRESENCE_IN_LOBBY
            acc.in_gaming = False
            room = self.rooms_by_id.get(rid)
            if room is None:
                return
            shard_id = room.shard_id
            was_public = room.is_public
            if room.host_uid == acc.uid:
                peers = self._room_peer_conns(room, exclude_uid=acc.uid)
                for s in room.slots:
                    puid = int(s["uid"])
                    if puid and puid in self.accounts_by_uid and puid != acc.uid:
                        pacc = self.accounts_by_uid[puid]
                        pacc.current_room_id = 0
                        pacc.in_gaming = False
                        if pacc.status != PRESENCE_OFFLINE:
                            pacc.status = PRESENCE_IN_LOBBY
                del self.rooms_by_id[rid]
                self.fake_to_room_id.pop(room.fakeroomid, None)
                disband_evt = encode_r2g_roomevent(
                    ROOM_EVENT_HOST_DISBANDED, eventtext="Host disbanded the room"
                )
            else:
                disband_evt = b""
                vacated_idx = 0
                for idx, s in enumerate(room.slots):
                    if int(s["uid"]) == acc.uid:
                        room.slots[idx] = self._make_empty_slots(8)[idx]
                        vacated_idx = idx
                        break
                peers = self._room_peer_conns(room)
                upd_info = encode_r2g_roominfo(room.to_slot_delta_dict(vacated_idx))

        if disband_evt:
            for pc in peers:
                pc.send_return(MTYPE_R2G_ROOM_EVENT, "r2g_roomevent", disband_evt)
        else:
            for pc in peers:
                pc.send_return(MTYPE_R2G_ROOM_INFO, "r2g_roominfo", upd_info)
        self._broadcast_presence_to_friends(acc)
        if was_public:
            self._broadcast_shard_roomlist(shard_id)

    @staticmethod
    def _is_ai_slot(slot: dict) -> bool:
        return (
            int(slot.get("occupied", 0)) == SLOT_OCCUPIED_ACTIVE
            and int(slot.get("uid", 0)) == 0
            and (SLOT_ISAI_HARD <= int(slot.get("isai", SLOT_ISAI_HUMAN_OR_NONE)) <= SLOT_ISAI_EASY)
        )

    def _room_peer_conns(self, room: MockRoom, exclude_uid: int = 0) -> list[_GatewayClientConn]:
        out = []
        for s in room.slots:
            uid = int(s.get("uid", 0))
            if uid > 0 and uid != exclude_uid and not self._is_ai_slot(s):
                c = self.active_conns_by_uid.get(uid)
                if c is not None:
                    out.append(c)
        return out

    def _apply_map_slot_cap(self, room: MockRoom, new_max_players: int) -> None:
        cap = max(1, min(8, int(new_max_players)))
        room.mapmaxplayers = cap
        empty_template = self._make_empty_slots(8)
        for idx in range(8):
            occ = int(room.slots[idx]["occupied"])
            if idx < cap:
                if occ == SLOT_OCCUPIED_CLOSED or occ < 0:
                    room.slots[idx] = dict(empty_template[idx], occupied=SLOT_OCCUPIED_OPEN)
            else:
                if occ == SLOT_OCCUPIED_OPEN or self._is_ai_slot(room.slots[idx]):
                    room.slots[idx] = dict(empty_template[idx], occupied=SLOT_OCCUPIED_CLOSED)

    def _handle_room_mutation(
        self, conn: _GatewayClientConn, acc: MockAccount, cp: dict
    ) -> None:
        key = cp["key"]
        v1 = cp["valint1"]
        v2 = cp["valint2"]

        with self.lock:
            room = self.rooms_by_id.get(acc.current_room_id)
            if room is None:
                return
            if self.strict_room_is_public_routing and (bool(cp.get("isPublic", False)) != bool(room.is_public)):
                # Live HTPlatform routes mtype=102 to public vs private room shard by c2g_ChangeParam.isPublic!
                return
            is_host = (room.host_uid == acc.uid)
            my_slot_idx = next(
                (i for i, s in enumerate(room.slots) if int(s["uid"]) == acc.uid), -1
            )
            if my_slot_idx < 0:
                return

            def can_edit_slot(slot_idx: int) -> bool:
                if not (0 <= slot_idx < 8):
                    return False
                if slot_idx == my_slot_idx:
                    return True
                return is_host and self._is_ai_slot(room.slots[slot_idx])

            info_dict: dict | None = None
            broadcast_list = False

            if key == ROOM_KEY_SIDE and can_edit_slot(v1):
                room.slots[v1]["side"] = v2
                if not is_host and v1 == my_slot_idx:
                    room.slots[v1]["isready"] = 0
                info_dict = room.to_slot_delta_dict(v1)
            elif key == ROOM_KEY_COLOR and can_edit_slot(v1):
                room.slots[v1]["color"] = v2
                if not is_host and v1 == my_slot_idx:
                    room.slots[v1]["isready"] = 0
                info_dict = room.to_slot_delta_dict(v1)
            elif key == ROOM_KEY_LOCATION and can_edit_slot(v1):
                room.slots[v1]["location"] = v2
                if not is_host and v1 == my_slot_idx:
                    room.slots[v1]["isready"] = 0
                info_dict = room.to_slot_delta_dict(v1)
            elif key == ROOM_KEY_TEAM and can_edit_slot(v1):
                room.slots[v1]["team"] = v2
                if not is_host and v1 == my_slot_idx:
                    room.slots[v1]["isready"] = 0
                info_dict = room.to_slot_delta_dict(v1)
            elif key == ROOM_KEY_GUEST_READY:
                if not is_host:
                    cur = int(room.slots[my_slot_idx]["isready"])
                    if v2 != 0:
                        # Live server semantics (v2.0): key=35, valint2=1 is idempotent Set-Ready!
                        # If already isready == 1, live server keeps isready == 1 and emits NO 302 delta.
                        if cur != 1:
                            room.slots[my_slot_idx]["isready"] = 1
                            info_dict = room.to_slot_delta_dict(my_slot_idx)
                    elif not self.strict_slot_mutation_unready_only:
                        if cur != 0:
                            room.slots[my_slot_idx]["isready"] = 0
                        info_dict = room.to_slot_delta_dict(my_slot_idx)
            elif key == ROOM_KEY_CHANGE_MAP and is_host:
                # Verified @ 0x51bbf8 / 0x51c038 / 0x51c094 / 0x51f350 -> 0x52fd90:
                # valstr = mapKey, valint1 = mapMode (1..12 -> r2g_roominfo.maptype tag 8 & r2g_gameStart.MapMode tag 4),
                # valint2 = gameMode (1=RA2, 2=YR, 4=GH -> r2g_roominfo.gamemode tag 4 & r2g_gameStart.GameMode tag 3),
                # valint3 = mapMaxPlayers (2..8, or 0 unchanged).
                new_key = cp["valstr"] or room.map_key
                map_changed = (new_key != room.map_key)
                meta = self.maps_catalog.get(new_key)
                room.map_key = new_key
                room.mapname = cp["valstr2"] or (meta["title"] if meta else (room.mapname if not map_changed else new_key))
                v3 = int(cp.get("valint3", 0))
                if 1 <= v1 <= 12:
                    room.mapmode = v1
                    room.maptype = v1
                if int(cp["valint2"]) > 0:
                    room.gamemode = int(cp["valint2"])
                if meta is not None:
                    new_max = meta["max_players"]
                elif 1 <= v3 <= 8:
                    new_max = v3
                elif map_changed and 1 <= v1 <= 8:
                    new_max = v1
                else:
                    new_max = room.mapmaxplayers
                self._apply_map_slot_cap(room, new_max)
                # Changing map resets human guest ready flags
                if map_changed:
                    for s in room.slots:
                        if (
                            int(s["occupied"]) == SLOT_OCCUPIED_ACTIVE
                            and not self._is_ai_slot(s)
                            and int(s["uid"]) != room.host_uid
                        ):
                            s["isready"] = 0
                info_dict = room.to_roominfo_dict(is_init=False, datatype=ROOM_INFO_DATATYPE_FULL)
                broadcast_list = room.is_public
            elif key == ROOM_KEY_SYNC_MAP_INFO and is_host:
                # Verified @ 0x51f25f (OnMapLoaded): valstr=mapDisplayName, valint1=mapMaxPlayers, valint2=hasCustomINI, valint3=isAres
                if cp["valstr"]:
                    room.mapname = cp["valstr"]
                if 1 <= v1 <= 8:
                    self._apply_map_slot_cap(room, v1)
                room.ares = 1 if int(cp["valint3"]) != 0 else 0
                info_dict = room.to_roominfo_dict(is_init=False, datatype=ROOM_INFO_DATATYPE_FULL)
                broadcast_list = room.is_public
            elif key in (ROOM_KEY_PARAM_CHECK, ROOM_KEY_PARAM_COMBO) and is_host:
                if 0 <= v1 < len(room.params):
                    room.params[v1] = v2
                    info_dict = room.to_params_delta_dict()
            elif key == ROOM_KEY_SLOT_ADMIN and is_host and 0 <= v1 < 8 and v1 != my_slot_idx:
                slot = room.slots[v1]
                empty_slot = self._make_empty_slots(8)[v1]
                if v2 in (SLOT_ACTION_OPEN, SLOT_ACTION_CLOSE):
                    # NickMenuSelect (@ 0x51a636): 1=Open (also removes AI / kicks human), 2=Close (also removes AI / kicks human)
                    if int(slot["occupied"]) == SLOT_OCCUPIED_ACTIVE and int(slot["uid"]) > 0:
                        kicked_uid = int(slot["uid"])
                        room.kicked_uids.add(kicked_uid)
                        kicked_conn = self.active_conns_by_uid.get(kicked_uid)
                        kicked_acc = self.accounts_by_uid.get(kicked_uid)
                        if kicked_acc is not None:
                            kicked_acc.current_room_id = 0
                            kicked_acc.status = PRESENCE_IN_LOBBY
                        if kicked_conn is not None:
                            kicked_conn.send_return(
                                MTYPE_R2G_ROOM_EVENT,
                                "r2g_roomevent",
                                encode_r2g_roomevent(ROOM_EVENT_KICKED, eventtext="Kicked by room host"),
                            )
                    target_occ = SLOT_OCCUPIED_OPEN if v2 == SLOT_ACTION_OPEN else SLOT_OCCUPIED_CLOSED
                    room.slots[v1] = dict(empty_slot, occupied=target_occ)
                    info_dict = room.to_slot_delta_dict(v1)
                    broadcast_list = room.is_public
                elif v2 in (SLOT_ACTION_ADD_AI_EASY, SLOT_ACTION_ADD_AI_NORMAL, SLOT_ACTION_ADD_AI_HARD):
                    if int(slot["occupied"]) != SLOT_OCCUPIED_ACTIVE or self._is_ai_slot(slot):
                        ai_diff_by_action = {
                            SLOT_ACTION_ADD_AI_EASY: SLOT_ISAI_EASY,
                            SLOT_ACTION_ADD_AI_NORMAL: SLOT_ISAI_NORMAL,
                            SLOT_ACTION_ADD_AI_HARD: SLOT_ISAI_HARD,
                        }
                        slot.update({
                            "uid": 0,
                            "nick": "",
                            "isai": ai_diff_by_action[v2],
                            "occupied": SLOT_OCCUPIED_ACTIVE,
                            "isready": 0,
                            "side": slot["side"] if (0 <= int(slot["side"]) <= 9 or int(slot["side"]) in (20, 21, 22)) else SIDE_RANDOM_ALL,
                            "color": slot["color"] if (0 <= int(slot["color"]) <= 7 or int(slot["color"]) == COLOR_RANDOM) else COLOR_RANDOM,
                            "location": slot["location"] if (0 <= int(slot["location"]) <= 7 or int(slot["location"]) == LOCATION_RANDOM) else LOCATION_RANDOM,
                        })
                        info_dict = room.to_slot_delta_dict(v1)
                        broadcast_list = room.is_public
            elif key == ROOM_KEY_CLOSE_EMPTY and is_host:
                for idx, s in enumerate(room.slots):
                    if int(s["occupied"]) == SLOT_OCCUPIED_OPEN:
                        s["occupied"] = SLOT_OCCUPIED_CLOSED
                info_dict = room.to_roominfo_dict(is_init=False, datatype=ROOM_INFO_DATATYPE_FULL)
                broadcast_list = room.is_public
            elif key == ROOM_KEY_TO_PUBLIC and is_host:
                room.is_public = True
                room.password = ""
                info_dict = room.to_roominfo_dict(is_init=False, datatype=ROOM_INFO_DATATYPE_FULL)
                broadcast_list = True
            elif key == ROOM_KEY_ANNOUNCE and is_host:
                # Verified @ 0x54c3d0..0x54c505 & 0x52ad7b..0x52aea4: Host + VIP sets <= 20 chars -> 303 eventid=23
                if acc.vip_expire <= 0:
                    return
                room.announce = (cp["valstr"] or "")[:ROOM_ANNOUNCE_MAX_CHARS]
                evt = encode_r2g_roomevent(ROOM_EVENT_ANNOUNCEMENT, eventtext=room.announce)
                peers = self._room_peer_conns(room)
                for pc in peers:
                    pc.send_return(MTYPE_R2G_ROOM_EVENT, "r2g_roomevent", evt)
                return
            elif key == ROOM_KEY_CHAT:
                # Verified @ 0x518134..0x518307 & 0x52b289..0x52b2fc -> 0x51c6c0:
                # <= 30 chars, 2.0s anti-spam cooldown, tag 2 eventtext = raw message body, tag 4 eventtext2 = sender nick!
                if acc.mute_remain_match > 0 or acc.mute_remain_time > int(time.time()):
                    return
                raw_msg = (cp["valstr"] or "")[:ROOM_CHAT_MAX_CHARS]
                if not raw_msg.strip():
                    return
                now_mono = time.monotonic()
                if self.enforce_room_chat_cooldown and (now_mono - acc.last_room_chat_at) < ROOM_CHAT_COOLDOWN_SEC:
                    return
                acc.last_room_chat_at = now_mono
                chat_evt = encode_r2g_roomevent(
                    ROOM_EVENT_CHAT,
                    eventtext=raw_msg,
                    eventint=acc.uid,
                    eventtext2=acc.nick,
                )
                for pc in self._room_peer_conns(room):
                    pc.send_return(MTYPE_R2G_ROOM_EVENT, "r2g_roomevent", chat_evt)
                return
            elif key == ROOM_KEY_START_MATCH and is_host:
                room.ares = 1 if v1 != 0 else room.ares
                self._try_start_match(conn, acc, room)
                return
            elif key == ROOM_KEY_CONFIRM_START and is_host:
                room.ares = 1 if v1 != 0 else room.ares
                self._confirm_start_match(conn, room, cp)
                return
            elif key == ROOM_KEY_GAME_END:
                acc.in_gaming = False
                acc.status = PRESENCE_IN_ROOM
                if room.is_started:
                    room.is_started = False
                    for s in room.slots:
                        if int(s["occupied"]) == SLOT_OCCUPIED_ACTIVE and not self._is_ai_slot(s):
                            s["isready"] = 1 if int(s["uid"]) == room.host_uid else 0
                    broadcast_list = room.is_public
                info_dict = room.to_roominfo_dict(is_init=False, datatype=ROOM_INFO_DATATYPE_FULL)

            if info_dict is not None:
                info_pkt = encode_r2g_roominfo(info_dict)
                peers = self._room_peer_conns(room)
            else:
                info_pkt = b""
                peers = []
            shard_id = room.shard_id

        if info_pkt:
            for pc in peers:
                pc.send_return(MTYPE_R2G_ROOM_INFO, "r2g_roominfo", info_pkt)
        if broadcast_list:
            self._broadcast_shard_roomlist(shard_id)

    def _validate_start_preconditions(
        self, host_conn: _GatewayClientConn, room: MockRoom
    ) -> tuple[list[dict], set[int]] | None:
        active_slots = [s for s in room.slots if int(s["occupied"]) == SLOT_OCCUPIED_ACTIVE]
        if len(active_slots) < 2:
            host_conn.send_return(
                MTYPE_R2G_ROOM_EVENT,
                "r2g_roomevent",
                encode_r2g_roomevent(
                    ROOM_EVENT_TOO_MANY_PLAYERS, eventtext="At least 2 active slots required"
                ),
            )
            return None

        for s in active_slots:
            if (
                not self._is_ai_slot(s)
                and int(s["uid"]) != room.host_uid
                and int(s["isready"]) != 1
            ):
                host_conn.send_return(
                    MTYPE_R2G_ROOM_EVENT,
                    "r2g_roomevent",
                    encode_r2g_roomevent(ROOM_EVENT_NOT_READY, eventtext="Guest not ready"),
                )
                return None

        seen_locs: set[int] = set()
        seen_colors: set[int] = set()
        for s in active_slots:
            is_spec = (not self._is_ai_slot(s)) and int(s["side"]) == SIDE_SPECTATOR
            if is_spec:
                continue
            loc = int(s["location"])
            if 0 <= loc <= 7:
                if loc in seen_locs:
                    host_conn.send_return(
                        MTYPE_R2G_ROOM_EVENT,
                        "r2g_roomevent",
                        encode_r2g_roomevent(ROOM_EVENT_DUP_LOCATION, eventtext="Duplicate spawn"),
                    )
                    return None
                seen_locs.add(loc)
            col = int(s["color"])
            if 0 <= col <= 7:
                if col in seen_colors:
                    host_conn.send_return(
                        MTYPE_R2G_ROOM_EVENT,
                        "r2g_roomevent",
                        encode_r2g_roomevent(ROOM_EVENT_DUP_COLOR, eventtext="Duplicate color"),
                    )
                    return None
                seen_colors.add(col)
        return active_slots, seen_colors

    def _try_start_match(
        self, host_conn: _GatewayClientConn, host_acc: MockAccount, room: MockRoom
    ) -> None:
        checked = self._validate_start_preconditions(host_conn, room)
        if checked is None:
            return
        active_slots, seen_colors = checked
        if not self.require_prelaunch_handshake:
            self._commit_start_match(room, active_slots, seen_colors)
            return

        human_count = sum(1 for s in active_slots if not self._is_ai_slot(s))
        room.pending_prelaunch = True
        now_ts = int(time.time())
        tunnel_ep = f"{self.host}:{self.http_port}"
        # Verified @ 0x52b48c..0x52b75e:
        # - eventint <= 1 (1P vs AI): client replies key=42, valstr="0", valint1=isAres(0), valint2=0
        # - eventint > 1 (2P..8P): client probes HTTP GET http://<eventtext>/request?clients=<eventint>&token=<eventtext2>&timestamp=<eventlong1>&uid=<eventint3>&r=<eventint4>&u=<eventtext3>
        #   (falling back to tag 5 bytes eventint2 with valint2=1) and replies key=42, valstr=<trimmedBody>
        evt_payload = encode_r2g_roomevent(
            ROOM_EVENT_PRELAUNCH_HANDSHAKE,
            eventtext=tunnel_ep if human_count > 1 else "",
            eventint=human_count,
            eventtext2=f"mock-tunnel-tok-{room.roomid}" if human_count > 1 else "",
            eventint2=tunnel_ep if human_count > 1 else "",
            eventint3=host_acc.uid if human_count > 1 else 0,
            eventint4=room.roomid if human_count > 1 else 0,
            eventlong1=now_ts if human_count > 1 else 0,
            eventtext3=host_acc.nick if human_count > 1 else "",
        )
        host_conn.send_return(MTYPE_R2G_ROOM_EVENT, "r2g_roomevent", evt_payload)

    @staticmethod
    def _parse_allocated_tunnel_ports(confirm_val: str) -> list[int]:
        if not confirm_val or confirm_val == "0":
            return []
        try:
            parsed = json.loads(confirm_val)
            if isinstance(parsed, list):
                ports = [int(x) for x in parsed if 0 < int(x) <= 65535]
                if ports:
                    return ports
        except (ValueError, TypeError):
            pass
        tokens = re.findall(r"\b([0-9]{2,5})\b", confirm_val)
        return [int(t) for t in tokens if 0 < int(t) <= 65535]

    def _confirm_start_match(
        self, host_conn: _GatewayClientConn, room: MockRoom, cp: dict
    ) -> None:
        if room.is_started:
            return
        confirm_val = (cp.get("valstr") or "").strip()
        if not confirm_val:
            # Both 0x562f81 (valstr="0") and 0x52b60a (non-empty HTTP /request body) require non-empty valstr!
            return
        checked = self._validate_start_preconditions(host_conn, room)
        if checked is None:
            return
        room.pending_prelaunch = False
        active_slots, seen_colors = checked
        allocated_ports = self._parse_allocated_tunnel_ports(confirm_val)
        self._commit_start_match(room, active_slots, seen_colors, allocated_ports=allocated_ports)

    def _commit_start_match(
        self,
        room: MockRoom,
        active_slots: list[dict],
        seen_colors: set[int],
        *,
        allocated_ports: list[int] | None = None,
    ) -> None:
        room.is_started = True
        game_id = self._next_game_id
        self._next_game_id += 1
        seed = 100000 + game_id

        used_colors = set(seen_colors)
        start_players = []
        human_count = 0
        ai_count = 0
        human_ports = list(allocated_ports or [])
        for idx, s in enumerate(active_slots):
            is_ai_slot = self._is_ai_slot(s)
            if is_ai_slot:
                ai_count += 1
                wire_isai = int(s["isai"])
                assigned_port = 0 if human_ports else (28581 + idx)
            else:
                assigned_port = (
                    human_ports[human_count]
                    if human_count < len(human_ports)
                    else (28581 + idx)
                )
                human_count += 1
                wire_isai = SLOT_ISAI_HUMAN_OR_NONE
                s["isready"] = 2  # Still In-Game
                pacc = self.accounts_by_uid.get(int(s["uid"]))
                if pacc is not None:
                    pacc.in_gaming = True

            raw_side = int(s["side"])
            if raw_side == SIDE_RANDOM_ALL or raw_side < 0:
                resolved_side = (seed + idx * 3) % 10
            elif raw_side == SIDE_RANDOM_ALLIES:
                resolved_side = (seed + idx * 3) % 5
            elif raw_side == SIDE_RANDOM_SOVIET:
                resolved_side = 5 + ((seed + idx * 3) % 4)
            else:
                resolved_side = raw_side

            raw_col = int(s["color"])
            if 0 <= raw_col <= 7:
                resolved_col = raw_col
            else:
                free_cols = [c for c in range(8) if c not in used_colors]
                resolved_col = free_cols[(seed + idx) % len(free_cols)] if free_cols else (idx % 8)
                used_colors.add(resolved_col)

            # Live server preserves Location == 20 (LOCATION_RANDOM) in r2g_gameStart (@ 0x529cf5)!
            raw_loc = int(s["location"])
            resolved_loc = raw_loc if (0 <= raw_loc <= 7) else LOCATION_RANDOM

            start_players.append({
                "Nick": s["nick"],
                "Side": resolved_side,
                "Color": resolved_col,
                "Location": resolved_loc,
                "Team": int(s["team"]),
                "isai": wire_isai,
                "Port": (
                    to_signed_int16_wire_port(assigned_port)
                    if (self.emit_signed_int16_vports and assigned_port > 0)
                    else assigned_port
                ),
                "UID": int(s["uid"]),
                "ouid": 0,
                "acco": "",
            })

        gs_payload = encode_r2g_gamestart({
            "map": room.map_key,
            "Seed": seed,
            "GameMode": room.gamemode if room.gamemode > 0 else HT_ENGINE_MODE_YR,
            "MapMode": room.effective_mapmode(),
            "Tunnel": self.host,
            "params": list(room.params),
            "Players": start_players,
            "PlayerCount": human_count,
            "AIPlayers": ai_count,
            "TunnelPort": self.udp_relay.port,
            "Ares": room.ares,
            "isSinglePlayer": human_count <= 1,
            "gameID": game_id,
            "oldstyle": room.oldstyle,
        })
        peers = self._room_peer_conns(room)
        for pc in peers:
            pc.send_return(MTYPE_R2G_GAME_START, "r2g_gameStart", gs_payload)
        if room.is_public:
            self._broadcast_shard_roomlist(room.shard_id)

    # --- Friends, Presence, Private Chat & Invitations ---

    def _friend_entry_for_viewer(self, viewer: MockAccount, friend: MockAccount, chats=None) -> dict:
        eff_status = (
            PRESENCE_IN_GAME
            if (friend.in_gaming and friend.status in (PRESENCE_IN_ROOM, PRESENCE_IN_GAME))
            else friend.status
        )
        return {
            "uid": friend.uid,
            "nick": friend.nick,
            "remark": viewer.remarks.get(friend.uid, ""),
            "headimg": friend.headimg,
            "status": eff_status,
            "lastlogin": friend.last_login,
            "chats": list(chats or []),
            "roomid": friend.current_room_id if eff_status == PRESENCE_IN_ROOM else 0,
            "ExtraTitle": friend.extratitle,
            "gatesid": friend.gateway_id or "official-main",
        }

    def _push_friend_roster(self, conn: _GatewayClientConn, acc: MockAccount) -> None:
        with self.lock:
            entries = []
            for fuid in sorted(acc.friends):
                fr = self.accounts_by_uid.get(fuid)
                if fr is None:
                    continue
                queued = acc.offline_chats.pop(fuid, [])
                entries.append(self._friend_entry_for_viewer(acc, fr, chats=queued))
            payload = encode_g2c_friend_lists(entries, msg_type=FRIEND_MSG_SET_LIST)
        conn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", payload)

    def _broadcast_presence_to_friends(
        self, acc: MockAccount, status_override: int | None = None
    ) -> None:
        with self.lock:
            targets: list[tuple[_GatewayClientConn, bytes]] = []
            for fuid in acc.friends:
                fconn = self.active_conns_by_uid.get(fuid)
                facc = self.accounts_by_uid.get(fuid)
                if fconn is None or facc is None:
                    continue
                entry = self._friend_entry_for_viewer(facc, acc)
                if status_override is not None:
                    entry["status"] = status_override
                targets.append((
                    fconn,
                    encode_g2c_friend_lists([entry], msg_type=FRIEND_MSG_UPDATE_FRIEND),
                ))
        for fconn, pkt in targets:
            fconn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt)

    def _handle_friend_op(
        self, conn: _GatewayClientConn, acc: MockAccount, cp: dict
    ) -> None:
        key = cp["key"]

        if key == FRIEND_KEY_ADD:
            target_nick = cp["valstr"].strip()
            with self.lock:
                target = next(
                    (a for a in self.accounts_by_uid.values() if a.nick == target_nick),
                    None,
                )
                if target is None or target.uid == acc.uid or acc.uid in target.blacklist:
                    return
                target.pending_requests_from.add(acc.uid)
                tconn = self.active_conns_by_uid.get(target.uid)
                pkt = encode_g2c_friend_lists(
                    [self._friend_entry_for_viewer(target, acc)],
                    msg_type=FRIEND_MSG_ADD_FRIEND,
                )
            if tconn is not None:
                tconn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt)

        elif key == FRIEND_KEY_ACCEPT:
            req_uid = int(cp["valint1"])
            with self.lock:
                requester = self.accounts_by_uid.get(req_uid)
                if requester is None:
                    return
                acc.pending_requests_from.discard(req_uid)
                acc.friends.add(req_uid)
                requester.friends.add(acc.uid)
                rconn = self.active_conns_by_uid.get(req_uid)
                pkt_to_acc = encode_g2c_friend_lists(
                    [self._friend_entry_for_viewer(acc, requester)],
                    msg_type=FRIEND_MSG_ADD_FRIEND,
                )
                pkt_to_req = encode_g2c_friend_lists(
                    [self._friend_entry_for_viewer(requester, acc)],
                    msg_type=FRIEND_MSG_ADD_FRIEND,
                )
            conn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt_to_acc)
            if rconn is not None:
                rconn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt_to_req)

        elif key == FRIEND_KEY_DELETE:
            fuid = int(cp["valint1"])
            with self.lock:
                friend = self.accounts_by_uid.get(fuid)
                acc.friends.discard(fuid)
                acc.remarks.pop(fuid, None)
                fconn = None
                pkt = b""
                if friend is not None:
                    friend.friends.discard(acc.uid)
                    friend.remarks.pop(acc.uid, None)
                    fconn = self.active_conns_by_uid.get(fuid)
                    pkt = encode_g2c_friend_lists(
                        [{"uid": acc.uid, "nick": acc.nick}],
                        msg_type=FRIEND_MSG_REMOVE_FRIEND,
                    )
            if fconn is not None and pkt:
                fconn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt)

        elif key == FRIEND_KEY_SET_REMARK:
            fuid = int(cp["valint1"])
            remark = cp["valstr"][:6]
            with self.lock:
                acc.remarks[fuid] = remark
                pkt = encode_g2c_friend_lists(
                    [{"uid": fuid, "remark": remark}],
                    msg_type=FRIEND_MSG_REMARK_UPDATED,
                )
            conn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt)

        elif key == FRIEND_KEY_SEND_CHAT:
            fuid = int(cp["valint1"])
            msg_text = cp["valstr"]
            now_ts = int(time.time())
            with self.lock:
                target = self.accounts_by_uid.get(fuid)
                if target is None or acc.uid in target.blacklist:
                    return
                chat_item = {"senddate": now_ts, "chatdata": msg_text}
                tconn = self.active_conns_by_uid.get(fuid)
                if tconn is None:
                    target.offline_chats.setdefault(acc.uid, []).append(chat_item)
                    return
                entry = self._friend_entry_for_viewer(target, acc, chats=[chat_item])
                pkt = encode_g2c_friend_lists([entry], msg_type=FRIEND_MSG_NEW_CHAT)
            tconn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt)

        elif key in (FRIEND_KEY_ROOM_INVITE, 0):
            # Verified @ 0x50cfc8..0x50d0a5 -> 0x52f3e4 -> 0x50d918 & live :17411 capture:
            # Outgoing mtype=108 key=7: valint1=friend_uid, valint2=roomid, valstr=mapname,
            #   valint3=isPublic(0/1), valint4=isStarted(0/1), valstr2=plaintext_password.
            # Incoming mtype=308 MSGType=6: Friends[0].roomid=roomid,
            #   Friends[0].remark='<mapName><isPublic:0|1><isStarted:0|1>',
            #   Friends[0].chats[0].chatdata=plaintext_password (empty '' when unlocked; NEVER JSON!).
            fuid = int(cp["valint1"])
            with self.lock:
                room = self.rooms_by_id.get(acc.current_room_id)
                target = self.accounts_by_uid.get(fuid)
                tconn = self.active_conns_by_uid.get(fuid)
                if room is None or room.is_started or target is None or tconn is None:
                    return
                if acc.uid in target.blacklist:
                    return
                map_desc = cp["valstr"] or room.mapname
                pwd_plain = cp["valstr2"] if cp["valstr2"] else room.password
                is_pub_flag = bool(cp["valint3"]) if int(cp.get("valint3", 0)) != 0 else bool(room.is_public)
                is_started_flag = (
                    bool(cp["valint4"]) if int(cp.get("valint4", 0)) != 0 else bool(room.is_started)
                )
                entry = self._friend_entry_for_viewer(
                    target,
                    acc,
                    chats=[{"senddate": int(time.time()), "chatdata": pwd_plain}],
                )
                entry["remark"] = format_friend_room_invite_remark(
                    map_desc, is_pub_flag, is_started_flag
                )
                entry["roomid"] = int(cp["valint2"]) if int(cp["valint2"]) > 0 else room.roomid
                pkt = encode_g2c_friend_lists([entry], msg_type=FRIEND_MSG_INVITED)
            tconn.send_return(MTYPE_G2C_FRIEND_LISTS, "g2c_FriendLists", pkt)

        elif key == FRIEND_KEY_QUERY_BLACKLIST:
            with self.lock:
                bl = [
                    {"uid": u, "nick": self.accounts_by_uid[u].nick}
                    for u in sorted(acc.blacklist)
                    if u in self.accounts_by_uid
                ]
            conn.send_return(
                MTYPE_G2C_BLACK_LISTS, "g2c_BlackLists", encode_g2c_black_lists(bl, 1)
            )

        elif key == FRIEND_KEY_SET_BLACKLIST:
            tuid = int(cp["valint1"])
            enable = int(cp["valint2"]) != 0
            with self.lock:
                if enable:
                    acc.blacklist.add(tuid)
                else:
                    acc.blacklist.discard(tuid)
                bl = [
                    {"uid": u, "nick": self.accounts_by_uid[u].nick}
                    for u in sorted(acc.blacklist)
                    if u in self.accounts_by_uid
                ]
            conn.send_return(
                MTYPE_G2C_BLACK_LISTS, "g2c_BlackLists", encode_g2c_black_lists(bl, 1)
            )

    def _handle_hall_broadcast_invite(
        self, conn: _GatewayClientConn, acc: MockAccount
    ) -> None:
        now = time.monotonic()
        with self.lock:
            room = self.rooms_by_id.get(acc.current_room_id)
            if room is None or room.is_started or not room.is_public or room.password:
                conn.send_return(
                    MTYPE_G2C_GENERIC_RETURN,
                    "g2c_genericreturn_class",
                    encode_g2c_generic_return(
                        1, "Cannot broadcast hall invite for private/locked room", flag=16
                    ),
                )
                return
            if (now - room.last_hall_invite_at) < 60.0:
                conn.send_return(
                    MTYPE_G2C_GENERIC_RETURN,
                    "g2c_genericreturn_class",
                    encode_g2c_generic_return(2, "Hall invite cooldown active", flag=16),
                )
                return
            room.last_hall_invite_at = now
            evt = encode_r2g_roomevent(
                ROOM_EVENT_CHAT,
                eventtext=f"[Invite] Join Room #{room.fakeroomid} ({room.mapname})",
                eventint=room.roomid,
                eventtext2=acc.nick,
                eventint3=room.fakeroomid,
            )
            hall_conns = [
                c for uid, c in self.active_conns_by_uid.items()
                if self.accounts_by_uid[uid].current_room_id == 0
            ]
        for hc in hall_conns:
            hc.send_return(MTYPE_R2G_ROOM_EVENT, "r2g_roomevent", evt)

    def _handle_map_op(self, conn: _GatewayClientConn, acc: MockAccount) -> None:
        conn.send_return(
            MTYPE_G2C_MAP_DATA,
            "g2c_MapData",
            encode_g2c_map_data(acc.starred_maps, msg_type=1),
        )

    def _handle_profile_op(self, conn: _GatewayClientConn, acc: MockAccount) -> None:
        my_info = b"".join([
            pb_field_bytes(1, encode_wire_text(acc.nick)),
            pb_field_varint(2, acc.vip_expire),
            pb_field_varint(3, acc.svip_expire),
            pb_field_varint(4, acc.experience),
            pb_field_varint(5, acc.headimg),
            pb_field_varint(6, acc.extratitle),
        ])
        conn.send_return(MTYPE_G2C_MY_INFO, "g2c_MyInfo", my_info)

    # --- Companion HTTP Server (Maps / .ra2mp / Mock QR / CI Control) ---

    def _start_http_server(self, host: str, port: int) -> tuple[ThreadingHTTPServer, int]:
        cluster = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                return

            def _send_json(self, status: int, obj: dict) -> None:
                body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def _send_bytes(self, status: int, raw: bytes, ctype: str = "application/octet-stream") -> None:
                self.send_response(status)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                parsed = urllib.parse.urlparse(self.path)
                path = parsed.path
                qs = urllib.parse.parse_qs(parsed.query)

                if path == "/health":
                    self._send_json(200, cluster.endpoints_info())
                    return
                if path == "/request":
                    # Authentic CnCNet/HTPlatform Tunnel port allocation endpoint (@ 0x5613c9..0x561690)
                    raw_clients = (qs.get("clients") or ["2"])[0]
                    try:
                        n_clients = max(1, min(8, int(raw_clients)))
                    except ValueError:
                        n_clients = 2
                    rec = {
                        "clients": n_clients,
                        "token": (qs.get("token") or [""])[0],
                        "timestamp": (qs.get("timestamp") or [""])[0],
                        "uid": (qs.get("uid") or [""])[0],
                        "r": (qs.get("r") or [""])[0],
                        "u": (qs.get("u") or [""])[0],
                    }
                    with cluster.lock:
                        cluster.last_tunnel_requests.append(rec)
                        if cluster.tunnel_vports and len(cluster.tunnel_vports) >= n_clients:
                            chosen_ports = list(cluster.tunnel_vports[:n_clients])
                        else:
                            chosen_ports = [28581 + idx for idx in range(n_clients)]
                    alloc_body = json.dumps(chosen_ports).encode("utf-8")
                    self._send_bytes(200, alloc_body, ctype="text/plain; charset=utf-8")
                    return
                if path == "/mock/state":
                    with cluster.lock:
                        st = {
                            "onlineUids": sorted(cluster.active_conns_by_uid.keys()),
                            "roomCount": len(cluster.rooms_by_id),
                            "udpForwardedPackets": cluster.udp_relay.forwarded_packets,
                        }
                    self._send_json(200, st)
                    return
                if path == "/ndown/htesport.beta.1.0.1.1.exe":
                    blob = cluster.mock_installer_blob
                    rng_hdr = self.headers.get("Range", "")
                    m_rng = re.match(r"^bytes=(\d+)-(\d+)$", rng_hdr.strip())
                    if m_rng:
                        s_idx = int(m_rng.group(1))
                        e_idx = min(len(blob) - 1, int(m_rng.group(2)))
                        if 0 <= s_idx <= e_idx < len(blob):
                            part = blob[s_idx : e_idx + 1]
                            self.send_response(206)
                            self.send_header("Content-Type", "application/octet-stream")
                            self.send_header("Accept-Ranges", "bytes")
                            self.send_header("Content-Range", f"bytes {s_idx}-{e_idx}/{len(blob)}")
                            self.send_header("Content-Length", str(len(part)))
                            self.end_headers()
                            self.wfile.write(part)
                            return
                        self._send_json(416, {"error": "range_not_satisfiable"})
                        return
                    self._send_bytes(200, blob)
                    return
                if path == "/Map.aspx":
                    # Simulates legacy map.ra2ol.com/Map.aspx 3,647-byte HTTP 200 HTML response
                    # that MUST NEVER be queried by HTPlatform clients or accepted as mp.dat!
                    html_head = (
                        b"<!DOCTYPE html><html><head><title>Legacy Map Endpoint</title></head>"
                        b"<body><p>Error: Map.aspx is not an HTPlatform CDN endpoint.</p><!-- "
                    )
                    html_tail = b" --></body></html>\r\n"
                    pad_len = 3647 - len(html_head) - len(html_tail)
                    trap_body = html_head + (b"X" * max(0, pad_len)) + html_tail
                    self._send_bytes(200, trap_body, ctype="text/html; charset=utf-8")
                    return
                if path in ("/1.txt", "/update/1.txt", "/maps/1.txt"):
                    # Authentic ProbeURL (@ 0x514e20) health endpoint: HTTP 200 + exact 1-byte '1'
                    self._send_bytes(200, b"1", ctype="text/plain; charset=utf-8")
                    return
                if path.startswith("/update/"):
                    rel_down = urllib.parse.unquote(path[len("/update/") :]).lstrip("/")
                    with cluster.lock:
                        bundle = cluster.update_bundles.get(rel_down)
                    if bundle is not None:
                        self._send_bytes(200, bundle, ctype="application/x-7z-compressed")
                        return
                    self._send_json(404, {"error": "update_package_not_found"})
                    return
                if path.startswith("/maps/"):
                    fname = urllib.parse.unquote(path[len("/maps/") :])
                    lower_fn = fname.lower()
                    # Reject double-extension URL bugs (e.g. foo.ra2mp.map or foo.ra2mp.ra2mp)
                    if lower_fn.endswith((".ra2mp.ra2mp", ".ra2mp.map", ".yrm.map", ".yrm.ra2mp", ".7z.map")):
                        self._send_json(404, {"error": "double_extension_invalid"})
                        return
                    if lower_fn.endswith(".7z"):
                        key = fname[:-3]
                        if key.lower() in cluster.cdn_404_official_keys:
                            self._send_json(404, {"error": "installer_only_official_map_not_on_cdn"})
                            return
                        meta = cluster.maps_catalog.get(key)
                        if meta is not None and meta.get("is_official") and meta.get("sevenzip_bytes"):
                            self._send_bytes(200, meta["sevenzip_bytes"], ctype="application/x-7z-compressed")
                            return
                    elif lower_fn.endswith(".ra2mp"):
                        meta = cluster.maps_catalog.get(fname) or cluster.maps_catalog.get(fname[:-6])
                        if meta is not None:
                            self._send_bytes(200, meta["ra2mp_bytes"])
                            return
                    elif lower_fn.endswith(".map"):
                        key = fname[:-4]
                        if key.lower() in cluster.cdn_404_official_keys:
                            self._send_json(404, {"error": "installer_only_official_map_not_on_cdn"})
                            return
                        meta = cluster.maps_catalog.get(key)
                        # Serve raw .map ONLY for official maps so custom .ra2mp maps never bypass DES-ECB unpacking!
                        if meta is not None and meta.get("is_official"):
                            self._send_bytes(200, meta["map_bytes"])
                            return
                    elif len(fname) == 40:
                        if lower_fn in cluster.cdn_404_official_keys:
                            self._send_json(404, {"error": "installer_only_official_map_not_on_cdn"})
                            return
                        meta = cluster.maps_catalog.get(fname)
                        if meta is not None and meta.get("is_official"):
                            self._send_bytes(200, meta["map_bytes"])
                            return
                    self._send_json(404, {"error": "asset_not_found"})
                    return
                if path == "/checklogin":
                    ticket = (qs.get("ticket") or [""])[0]
                    with cluster.lock:
                        qr = cluster.qr_tickets.get(ticket)
                    if qr is None:
                        self._send_json(404, {"status": "expired"})
                    elif not qr["confirmed"]:
                        self._send_json(200, {"status": "pending"})
                    else:
                        self._send_json(200, {
                            "status": "confirmed",
                            "username": qr["username"],
                            "password": qr["password"],
                        })
                    return
                self._send_json(404, {"error": "not_found"})

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0") or "0")
                raw = self.rfile.read(length) if length > 0 else b"{}"
                try:
                    body = json.loads(raw.decode("utf-8")) if raw else {}
                except json.JSONDecodeError:
                    body = {}

                if self.path == "/api/QR":
                    with cluster.lock:
                        tid = f"MOCK_QR_TICKET_{len(cluster.qr_tickets) + 1}"
                        cluster.qr_tickets[tid] = {
                            "confirmed": False,
                            "username": "commander_alpha",
                            "password": "mock-alpha-password",
                        }
                    self._send_json(200, {
                        "ticket": tid,
                        "qr_url": f"{cluster.http_base_url}/qrcode?ticket={tid}",
                    })
                    return
                if self.path == "/api/QR/confirm":
                    tid = str(body.get("ticket", ""))
                    with cluster.lock:
                        if tid not in cluster.qr_tickets:
                            self._send_json(404, {"error": "unknown_ticket"})
                            return
                        cluster.qr_tickets[tid]["confirmed"] = True
                        if body.get("username"):
                            cluster.qr_tickets[tid]["username"] = str(body["username"])
                        if body.get("password"):
                            cluster.qr_tickets[tid]["password"] = str(body["password"])
                    self._send_json(200, {"ok": True})
                    return
                if self.path == "/mock/burst":
                    ticks = int(body.get("ticks", 5))
                    interval_ms = int(body.get("interval_ms", 10))
                    shard_id = int(body.get("shard_id", 1))
                    n = cluster.trigger_roomlist_burst(
                        ticks=ticks, interval_ms=interval_ms, shard_id=shard_id
                    )
                    self._send_json(200, {"ok": True, "emitted": n})
                    return
                if self.path == "/mock/bump_update":
                    ver = int(body.get("version", 51))
                    pdown = str(body.get("pickbox_down", f"31/PickBox{ver}.7z"))
                    extra_rule = str(body.get("pickbox_extra_rule", "CrateRegen=3"))
                    updated = cluster.bump_pickbox_update(
                        version=ver,
                        pickbox_down=pdown,
                        pickbox_extra_rule=extra_rule,
                    )
                    self._send_json(200, {"ok": True, "updateData": updated})
                    return
                if self.path == "/mock/room_delta":
                    room_id = int(body.get("room_id", 0))
                    datatype = int(body.get("datatype", ROOM_INFO_DATATYPE_SLOT_MIN))
                    slot_index = int(body.get("slot_index", 0))
                    delay_ms = body.get("delay_ms")
                    pushed = cluster.push_room_delta(
                        room_id,
                        datatype,
                        slot_index=slot_index,
                        delay_ms=int(delay_ms) if delay_ms is not None else None,
                    )
                    self._send_json(200, {"ok": True, "pushed": pushed})
                    return
                self._send_json(404, {"error": "not_found"})

        httpd = ThreadingHTTPServer((host, port), Handler)
        actual_port = httpd.server_address[1]
        t = threading.Thread(target=httpd.serve_forever, name="HTMockHTTP", daemon=True)
        t.start()
        return httpd, actual_port


# ---------------------------------------------------------------------------
# 7. CLI Entrypoint for Subprocess / Swift Cross-Language Integration Tests
# ---------------------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Deterministic offline HTPlatform wire-level mock server."
    )
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--tcp-port", type=int, default=0, help="Primary TCP port (0 = ephemeral)")
    parser.add_argument("--http-port", type=int, default=0, help="Companion HTTP port (0 = ephemeral)")
    parser.add_argument("--udp-port", type=int, default=0, help="UDP tunnel relay port (0 = ephemeral)")
    parser.add_argument(
        "--secondary-rtts",
        default="25,70",
        help="Comma-separated simulated RTTs (ms) for secondary TCP gateways",
    )
    parser.add_argument("--seed-rooms", type=int, default=48, help="Initial seeded rooms count")
    parser.add_argument(
        "--print-ready-json",
        action="store_true",
        help="Print single-line JSON endpoint manifest on startup",
    )
    args = parser.parse_args(argv)

    rtts = tuple(int(x) for x in args.secondary_rtts.split(",") if x.strip())
    cluster = HTPlatformMockCluster(
        host=args.host,
        primary_tcp_port=args.tcp_port,
        secondary_rtts_ms=rtts,
        http_port=args.http_port,
        udp_port=args.udp_port,
        seed_massive_rooms=args.seed_rooms,
    )
    if args.print_ready_json:
        print(json.dumps(cluster.endpoints_info()), flush=True)
    else:
        info = cluster.endpoints_info()
        print(
            f"HTPlatform Mock listening on TCP {info['host']}:{info['tcp_port']} "
            f"(HTTP :{info['http_port']}, UDP :{info['udp_tunnel_port']})",
            flush=True,
        )
    try:
        while True:
            time.sleep(0.5)
    except KeyboardInterrupt:
        pass
    finally:
        cluster.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
