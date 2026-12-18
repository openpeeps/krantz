# A fast ZSH alternative written in Nim
#
# (c) 2026 George Lemon | GPL-v3 License
#          Made by Humans from OpenPeeps
#          https://github.com/georgelemon/krantz

import std/[os, osproc]

const nimSuite = currentSourcePath().parentDir() / "test_interactive.nim"

proc findKrantz(): string =
  let envBin = getEnv("KRANTZ")
  if envBin.len > 0:
    result = envBin
  else:
    let build = execCmdEx("clue build", options = {poStdErrToStdOut, poUsePath})
    if build.exitCode != 0:
      stderr.writeLine "krantz build failed:\n" & build.output
      quit(1)
    result = getCurrentDir() / "bin" / "krantz"
  # Sanity-check the binary non-interactively before running the suite:
  # bare `krantz` enters the REPL and would block forever, so probe with
  # `-h`, which prints usage and exits 0.
  let probe = execCmdEx(quoteShell(result) & " -h",
    options = {poStdErrToStdOut, poUsePath})
  if probe.exitCode != 0:
    stderr.writeLine "krantz at " & result & " failed `krantz -h`:\n" &
      probe.output
    quit(1)

proc main() =
  let krantz = findKrantz()
  echo "testing krantz at: ", krantz
  putEnv("KRANTZ", krantz)
  var cmd = "nim r " & quoteShell(nimSuite)
  for i in 1 .. paramCount():
    cmd.add(" " & quoteShell(paramStr(i)))
  # Stream the suite output live (inheriting stdout/stderr via execCmd)
  # instead of capturing it with execCmdEx, which buffered everything
  # until the end and made `clue test` look hung at "testing krantz at:".
  quit(execCmd(cmd))

main()
