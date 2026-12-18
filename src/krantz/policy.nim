# A fast ZSH alternative written in Nim
#
# (c) 2026 George Lemon | GPL-v3 License
#          Made by Humans from OpenPeeps
#          https://github.com/georgelemon/krantz

import std/[os, strutils, strformat]

import ./types

proc newPolicyEngine*(config: KrantzConfig): PolicyEngine =
  result = PolicyEngine(denyCommands: @[])
  if config.policy.deny.len > 0:
    for cmd in config.policy.deny:
      result.denyCommands.add(cmd.toLowerAscii())

proc normalizedName(s: string): string =
  ## Command identity for policy purposes: basename, lowercased, so
  ## `rm`, `./rm`, and `/bin/rm` are the same command.
  s.strip().toLowerAscii().extractFilename()

proc isAssignmentLike(s: string): bool =
  let eq = s.find('=')
  if eq <= 0: return false
  if not (s[0] == '_' or s[0].isAlphaAscii): return false
  for c in s[0..<eq]:
    if not (c == '_' or c.isAlphaNumeric): return false
  true

proc checkArgs*(engine: PolicyEngine, args: seq[string]): PolicyResult =
  ## Checks the effective command of `args`, unwrapping launchers that
  ## would otherwise hide it (`sudo rm`, `command rm`, `env FOO=1 rm`,
  ## `timeout 5 rm`). Note: command substitution is delegated to /bin/sh
  ## during expansion, before this check runs, so a denied command inside
  ## `$(...)` is not caught here; that is a known limitation.
  if args.len == 0:
    return PolicyResult(kind: prAllowed)

  var i = 0
  while i < args.len:
    let base = args[i].extractFilename().toLowerAscii()
    if base in ["sudo", "command", "exec"] and i + 1 < args.len:
      inc i
      while i < args.len and args[i].startsWith("-") and args[i] != "-":
        if base == "sudo" and
            args[i] in ["-u", "-g", "-h", "-p", "-C", "-T"] and
            not args[i].contains('='):
          i += 2
        else:
          inc i
      continue
    if base == "env" and i + 1 < args.len:
      inc i
      while i < args.len and
          (args[i].startsWith("-") or isAssignmentLike(args[i])):
        if args[i] == "-u" and i + 1 < args.len:
          i += 2
        else:
          inc i
      continue
    if base == "timeout" and i + 1 < args.len:
      inc i
      while i < args.len and args[i].startsWith("-") and args[i] != "-":
        inc i
      if i < args.len and args[i].len > 0 and args[i][0].isDigit:
        inc i
      continue
    break

  let effective = if i < args.len: args[i] else: args[0]
  let name = normalizedName(effective)
  if name.len == 0:
    return PolicyResult(kind: prAllowed)

  for denied in engine.denyCommands:
    if name == normalizedName(denied):
      return PolicyResult(
        kind: prDenied,
        message: fmt"command denied by policy: {denied}"
      )

  PolicyResult(kind: prAllowed)

proc check*(engine: PolicyEngine, cmdName: string): PolicyResult =
  checkArgs(engine, @[cmdName])
