# PWS on 5G NR — the 3GPP mechanics behind cmas-pws-5g-dragonos

## Where the alert physically travels

Unlike LTE (where everyone remembers "SIB12"), NR splits the Public Warning
System across three SIBs (TS 38.331 §6.3.2):

| SIB | Contents | Used for |
|-----|----------|----------|
| SIB6 | ETWS **primary** notification: message id, serial, warningType | earthquake/tsunami beep-first details-later |
| SIB7 | ETWS **secondary** notification: segmented warning text | the actual ETWS message body |
| SIB8 | CMAS notification: segmented warning text | all US CMAS alerts |

A phone in **RRC_IDLE** periodically reads SIB1; if SIB1's `si-SchedulingInfo`
lists an SI message carrying SIB6/7/8 it reads them and pops the alert. No
registration, no authentication, no integrity protection — that is the entire
attack surface (and the entire reason for the Faraday cage).

Scheduling is mandatory: a SIB is only transmitted if its number appears in
the cell's `si_sched_info` mapping. "Cell up but no alert" almost always means
the mapping is missing.

## The "real network" path vs. this tool

In a production network the alert originates at a CBC/CBCF and travels
**CBCF → AMF (N29/SBc or SBI) → gNB (NGAP `Write-Replace-Warning-Request`,
TS 38.413 §8.9)**, and the gNB then schedules SIB6/7/8 with the IEs from that
message. Ella Core does not relay PWS, and our gNB would only accept NGAP from
its associated AMF anyway — so this tool uses OCUDU's **config-file PWS
support**, which produces bit-identical SIBs without needing a CBCF:

- `cell_cfg.sib.etws` → SIB6 + SIB7
- `cell_cfg.sib.cmas` → SIB8
- `cell_cfg.sib.si_sched_info` → scheduling (REQUIRED)

OCUDU packs the plain-text into CB data (`cbs_encoder_impl.cpp`: GSM-7 default
alphabet with CBS 7-bit packing, or UCS-2 per the data coding scheme) and
segments it across SIBs (first segment 84 bytes, then 85) automatically.

## Field reference

### messageIdentifier (TS 23.041 §9.4.1.2.2)

| Decimal | Hex | Meaning |
|---|---|---|
| 4352 | 0x1100 | ETWS earthquake |
| 4353 | 0x1101 | ETWS tsunami |
| 4354 | 0x1102 | ETWS earthquake + tsunami |
| 4355 | 0x1103 | ETWS test message |
| 4356 | 0x1104 | ETWS other emergency |
| 4370 | 0x1112 | **CMAS Presidential Alert** (cannot be disabled) |
| 4371–4372 | 0x1113–14 | CMAS Extreme Alert (observed/likely) |
| 4373–4376 | 0x1115–18* | CMAS Severe Alert (immediate/expected) |
| 4377 | 0x1119 | CMAS AMBER Alert |
| 4378 | 0x111A | CMAS Required Monthly Test |
| 4379 | 0x111B | CMAS Exercise |
| 4380 | 0x111C | CMAS Operator Defined |
| 4383–4389 | 0x111F–25 | CMAS Public Safety Alerts |

(*exact decimal-to-hex mapping per the spec table; the tool uses decimal values)

### serialNumber (TS 23.041 §9.4.1.2.1)

16 bits: **GS (2) | Message Code (10) | Update Number (4)**.
Phones ignore a re-broadcast alert whose serial they have already seen —
which is why `gen_cmas_config.py` bumps a per-alert-type update counter on
every new alert and persists it in `/var/lib/cmas-pws-5g/serial_state`.
The tool widens that counter to 10 bits (0..1023, wraps 1023 → 0): type
bases are spaced `0x400` apart starting at `0x0C00` (`base[i] = 0x0C00 +
i*0x400`, same type order as the generator's table), so each alert type owns
a block of 1024 serials and the counter never collides with a neighbouring
type's block. State files written by the old 4-bit scheme (values 0..15)
remain valid 10-bit counter values — no migration needed.

### warningType (ETWS only, TS 23.041 §9.3.24)

2 bytes: warning type value + Emergency User Alert + Popup flags.
The tool uses `0x0980` (both alert-behavior flags set).

### dataCodingScheme (TS 23.038 §5)

`0x01` = GSM-7 default alphabet, English. OCUDU supports GSM-7 (`0x00..0x0f`,
`0x40..0x4f`, `0x50..0x5f`, `0xf0..0xff`) and UCS-2 variants; anything else
errors out at config parse time.

## Message size

One SIB7/SIB8 segment carries 84 bytes of CB data (later segments 85).
OCUDU chains up to 64 segments. GSM-7 packs ~1.14 chars/byte, so ~90 chars fit
in a single segment. Keep alerts short — phones display the first segment
prominently and paginate the rest.

## References

- TS 23.041 — Cell Broadcast Service / PWS message formats & IDs
- TS 38.331 — NR RRC; SIB6/7/8 contents, si-SchedulingInfo
- TS 38.413 — NGAP; Write-Replace-Warning / Kill-Warning procedures
- TS 23.038 — alphabets (GSM-7, UCS-2, data coding scheme)
- arXiv:2207.02506 — PWS spoofing research (why the cage matters)
