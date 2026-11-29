# JLINE_CHANGES.md — every edit this project made to JLine itself

The long ledger that used to live here was removed with the other intermediate notes on 2026-10-05.
This file is the accounting surface again: anything under `D:\JavaProjects\jline3.29` except `dbcli/`
and the renderer's own Java belongs on this page.

---

## 2026-11-29 — `windows-render.caps` advertises ANSI IRM

**Files.** `terminal/src/main/resources/org/jline/utils/windows-render.caps` (and the copy packed in
`lib/Jline3.jar` as `org/jline/utils/windows-render.caps`). Mirror and `.ti` live in
`src/c/conemu/terminfo/`; the gate requires the three reachable copies to be byte-identical.

**Why it cannot live only in render.dll.** A session that selected `windows-render` never sent
`smir`/`rmir` because the entry omitted them. After `-78` the renderer honours ANSI `CSI 4 h/l` and
refuses the private `CSI ?4 h/l` (DECSCLM). An honest entry has to name the sequence a reader may
send; leaving it out is a claim that insert mode has no body.

**Why not `windows-conemu.caps`.** That entry still describes sessions that ConEmu's own parser may
read, and that parser discards insert mode. Advertising `smir` there would lie about a parser this
library does not own.

**Spelling.** `smir=\E[4h`, `rmir=\E[4l`. Not `\E[?4h`. `mir` stays out: motion during insert is ICH.

**Witness.** `CapsDump` on `windows-render.caps` asserts the two strings and the decoded bytes
`ESC [ 4 h` / `ESC [ 4 l`. The same program on `windows-conemu.caps` still asserts both are absent.
`terminfo_check.sh` requires the jline source copy and the jar copy to match the mirror.

---

## 2026-11-29 — `windows-render.caps` advertises wrap, tabs and OSC 4

**Files.** The same three copies of `windows-render.caps` as the IRM entry above.

**Why it cannot live only in render.dll.** `ColorPalette.setColor` emits `initialize_color` only when
`can_change` is set; without `ccc`/`initc` a session that selected `windows-render` never sent OSC 4
even though the renderer honours it. `smam`/`rmam` and `hts`/`tbc` are the same honesty rule: the
model already does autowrap and the tab table.

**Why not `windows-conemu.caps`.** That entry still describes sessions ConEmu's parser may read.

**Spelling.** `smam=\E[?7h` / `rmam=\E[?7l` (never `\E[7h`). `hts=\EH`, `tbc=\E[3g`.
`initc` is `ColorPalette.XTERM_INITC` (`OSC 4 ; n ; rgb:RR/GG/BB ST`). `ccc` is the boolean.

**Witness.** CapsDump render-entry arm asserts the strings and tputs bytes; the conemu arm still
asserts all six absent. Three-copy identity is the terminfo gate.
