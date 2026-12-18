# A fast ZSH alternative written in Nim
#
# (c) 2026 George Lemon | GPL-v3 License
#          Made by Humans from OpenPeeps
#          https://github.com/georgelemon/krantz

import std/[os, strutils, tables]
import posix

import ./types
import ./history
import ./term

proc setpgid(pid: Pid, pgid: Pid): cint {.importc, header: "<unistd.h>".}
proc tcsetpgrp(fd: cint, pgid: Pid): cint {.importc, header: "<unistd.h>".}
proc tcgetpgrp(fd: cint): Pid {.importc, header: "<unistd.h>".}

const X_OK = 1.cint

proc isLocalExecutable(name: string): bool =
  ## True when `name` (no slash) is an executable regular file in the
  ## current directory, so a locally built binary runs by bare name
  ## (`somebin`) without a leading `./` or `.` in `PATH`.
  if name.len == 0 or name.contains('/'): return false
  let path = "./" & name
  if dirExists(path): return false
  posix.access(path.cstring, X_OK) == 0

proc sourceFile*(path: string): bool =
  var pipefds: array[2, cint]
  if posix.pipe(pipefds) != 0: return false
  let pid = fork()
  if pid < 0:
    discard close(pipefds[0]); discard close(pipefds[1])
    return false
  if pid == 0:
    discard close(pipefds[0])
    let srcShell = os.getEnv("SHELL", "/bin/sh")
    let srcShellName = srcShell.splitPath().tail
    discard dup2(pipefds[1], 1)
    discard close(pipefds[1])
    discard execlp(srcShell.cstring, srcShellName.cstring, "-c".cstring,
      (". " & path & " >/dev/null; export").cstring, nil)
    quit(1)
  discard close(pipefds[1])
  var buf: array[65536, char]
  var envOutput = ""
  while true:
    let n = posix.read(pipefds[0], buf[0].addr, 65536)
    if n <= 0: break
    for j in 0..<int(n): envOutput.add(buf[j])
  discard close(pipefds[0])
  var childStatus: cint = 0
  discard waitpid(pid, childStatus, 0)
  if not (WIFEXITED(childStatus) and WEXITSTATUS(childStatus) == 0):
    return false
  for line in envOutput.splitLines():
    if line.len == 0: continue
    var entry = line
    if entry.startsWith("export "): entry = entry[7..^1]
    let eq = entry.find('=')
    if eq <= 0: continue
    var val = entry[eq+1..^1]
    if val.len >= 2 and val[0] == '\'' and val[^1] == '\'':
      val = val[1..^2]
    os.putEnv(entry[0..eq-1], val)
  return true

proc toCstringArray(a: seq[string]): cstringArray =
  result = cast[cstringArray](alloc0(sizeof(cstring) * (a.len + 1)))
  for i in 0..<a.len:
    result[i] = cstring(a[i])

proc executePipeline*(pipe: Pipeline): int =
  let cmds = pipe.commands
  if cmds.len == 0: return 0

  var pids: seq[Pid]
  var pipes: seq[(cint, cint)]
  var pipelinePgid: Pid = 0
  let interactive = posix.isatty(0) != 0

  for i in 0..<cmds.len-1:
    var fds: array[2, cint]
    if posix.pipe(fds) != 0:
      return 1
    pipes.add((fds[0], fds[1]))

  var sigmask, oldmask, dummy: Sigset
  if not pipe.background and interactive:
    discard sigemptyset(sigmask)
    discard sigaddset(sigmask, SIGTTIN)
    discard sigaddset(sigmask, SIGTTOU)
    discard sigprocmask(SIG_BLOCK, sigmask, oldmask)
    prepareChildTerminal()

  for i, cmd in cmds:
    let pid = fork()
    if pid < 0:
      if not pipe.background and interactive:
        discard sigprocmask(SIG_SETMASK, oldmask, dummy)
      return 1

    if pid == 0:
      if not pipe.background and interactive:
        if i == 0:
          discard setpgid(0, 0)
          discard tcsetpgrp(0, getpid())
        discard sigprocmask(SIG_SETMASK, oldmask, dummy)

      if i > 0:
        discard dup2(pipes[i-1][0], 0)
      if i < cmds.len - 1:
        discard dup2(pipes[i][1], 1)

      for p in pipes:
        discard close(p[0])
        discard close(p[1])

      for redir in cmd.redirects:
        case redir.kind
        of rkInput:
          let fd = posix.open(redir.target.cstring, O_RDONLY)
          if fd < 0:
            stderr.writeLine("krantz: " & redir.target & ": No such file or directory")
            quit(1)
          discard dup2(fd, 0); discard close(fd)
        of rkOutput:
          let fd = posix.open(redir.target.cstring, O_WRONLY or O_CREAT or O_TRUNC, 0o644)
          if fd < 0:
            stderr.writeLine("krantz: " & redir.target & ": Cannot open")
            quit(1)
          discard dup2(fd, cint(redir.fd)); discard close(fd)
        of rkOutputAppend:
          let fd = posix.open(redir.target.cstring, O_WRONLY or O_CREAT or O_APPEND, 0o644)
          if fd < 0:
            stderr.writeLine("krantz: " & redir.target & ": Cannot open")
            quit(1)
          discard dup2(fd, cint(redir.fd)); discard close(fd)
        of rkFdDup:
          if redir.target == "-":
            discard close(cint(redir.fd))
          else:
            var targetFd: int
            if redir.target.len > 0 and redir.target[0] == '&':
              targetFd = parseInt(redir.target[1..^1])
            else:
              targetFd = parseInt(redir.target)
            discard dup2(cint(targetFd), cint(redir.fd))

      for v in cmd.envVars:
        putEnv(v[0], v[1])

      var argvSeq = @[cmd.args[0]]
      if cmd.args.len > 1:
        for a in cmd.args[1..^1]:
          argvSeq.add(a)

      let argv = toCstringArray(argvSeq)
      discard execvp(cstring(cmd.args[0]), argv)
      var e = errno

      # `PATH` lookup failed: fall back to an executable in the current
      # directory. `PATH` is searched first by `execvp` above, so a local
      # binary never shadows one found via `PATH`. Keep the first `errno`
      # when there is no local executable (the probe below would clobber
      # it, e.g. turning "command not found" into "Permission denied").
      if isLocalExecutable(cmd.args[0]):
        discard execvp(cstring("./" & cmd.args[0]), argv)
        e = errno
      if e == ENOENT:
        stderr.writeLine("krantz: command not found: " & cmd.args[0])
        quit(127)
      elif e == EACCES:
        stderr.writeLine("krantz: " & cmd.args[0] & ": Permission denied")
        quit(126)
      else:
        stderr.writeLine("krantz: " & cmd.args[0] & ": error")
        quit(126)

    else:
      if not pipe.background and interactive:
        if i == 0:
          pipelinePgid = pid
          discard setpgid(pid, pid)
          discard tcsetpgrp(0, pid)
        else:
          discard setpgid(pid, pipelinePgid)
      pids.add(pid)

  for p in pipes:
    discard close(p[0])
    discard close(p[1])

  if not pipe.background and interactive:
    discard sigprocmask(SIG_SETMASK, oldmask, dummy)

  if pipe.background:
    echo '[', pids[^1], "] ", pids[^1]
    return 0

  var lastStatus: cint = 0
  for pid in pids:
    var status: cint = 0
    while waitpid(pid, status, 0) < 0 and errno == EINTR:
      discard
    lastStatus = status

  if interactive:
    var restoreMask: Sigset
    discard sigemptyset(restoreMask)
    discard sigaddset(restoreMask, SIGTTIN)
    discard sigaddset(restoreMask, SIGTTOU)
    var restoreOld: Sigset
    discard sigprocmask(SIG_BLOCK, restoreMask, restoreOld)
    discard tcsetpgrp(0, getpgrp())
    discard sigprocmask(SIG_SETMASK, restoreOld, restoreMask)
    resetTerminalModes()

  if WIFEXITED(lastStatus):
    return int(WEXITSTATUS(lastStatus))
  if WIFSIGNALED(lastStatus):
    return 128 + int(WTERMSIG(lastStatus))
  return 1

proc executeParsedLine*(parsed: ParsedLine, state: var ShellState): int =
  if parsed.pipelines.len == 0: return 0

  for i, pipeline in parsed.pipelines:
    if i > 0 and i - 1 < parsed.separators.len:
      case parsed.separators[i-1]
      of psAndThen:
        if state.lastExitCode != 0: continue
      of psOrElse:
        if state.lastExitCode == 0: continue
      of psSequential:
        discard

    if pipeline.commands.len > 0:
      let firstCmd = pipeline.commands[0]

      if firstCmd.args.len == 0:
        result = 0; state.lastExitCode = 0
        continue

      let cmdName = firstCmd.args[0]
      if firstCmd.args.len > 0:
        if cmdName == "export":
          if firstCmd.args.len == 1:
            for k, v in os.envPairs():
              echo k, "=", v
          else:
            for i in 1..<firstCmd.args.len:
              let varName = firstCmd.args[i]
              if state.vars.hasKey(varName):
                putEnv(varName, state.vars[varName])
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "unset":
          for i in 1..<firstCmd.args.len:
            let varName = firstCmd.args[i]
            state.vars.del(varName)
            delEnv(varName)
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "exit":
          state.shouldExit = true
          if firstCmd.args.len > 1:
            result = parseInt(firstCmd.args[1])
          state.lastExitCode = result
          return
        if cmdName == "history":
          for e in getHistory(state):
            echo e[0], "  ", e[1]
          result = 0; state.lastExitCode = 0; continue
        if cmdName.find('/') >= 0 or cmdName.endsWith('/'):
          try:
            state.prevDir = getCurrentDir()
            putEnv("OLDPWD", state.prevDir)
            setCurrentDir(cmdName)
            putEnv("PWD", getCurrentDir())
            result = 0; state.lastExitCode = 0; continue
          except OSError:
            discard
        if cmdName == "cd":
          if firstCmd.args.len == 1:
            let home = getHomeDir()
            state.prevDir = getCurrentDir()
            putEnv("OLDPWD", state.prevDir)
            setCurrentDir(home)
            putEnv("PWD", home)
          elif firstCmd.args[1] == "-":
            let tmp = getCurrentDir()
            putEnv("OLDPWD", tmp)
            setCurrentDir(state.prevDir)
            state.prevDir = tmp
            putEnv("PWD", getCurrentDir())
          else:
            state.prevDir = getCurrentDir()
            putEnv("OLDPWD", state.prevDir)
            try:
              setCurrentDir(firstCmd.args[1])
              putEnv("PWD", getCurrentDir())
            except OSError:
              stderr.writeLine("krantz: cd: " & firstCmd.args[1] & ": No such file or directory")
              result = 1
              state.lastExitCode = 1
              continue
          result = 0
          state.lastExitCode = 0
          continue

        if cmdName == "source" or cmdName == ".":
          if firstCmd.args.len < 2:
            stderr.writeLine("krantz: source: missing filename")
            result = 1; state.lastExitCode = 1; continue
          if not sourceFile(firstCmd.args[1]):
            stderr.writeLine("krantz: source: error sourcing " & firstCmd.args[1])
            result = 1; state.lastExitCode = 1; continue
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "trash":
          if firstCmd.args.len == 1:
            stderr.writeLine("krantz: trash: missing operand")
            result = 1
            state.lastExitCode = 1
            continue
          let trashDir = getHomeDir() / ".Trash"
          var hadError = false
          for i in 1..<firstCmd.args.len:
            let src = firstCmd.args[i]
            try:
              moveFile(src, trashDir / src.splitPath().tail)
            except OSError:
              stderr.writeLine("krantz: trash: cannot move '" & src & "': No such file or directory")
              hadError = true
          result = if hadError: 1 else: 0
          state.lastExitCode = result
          continue

      if cmdName.find('/') < 0 and not cmdName.endsWith('/') and firstCmd.args.len == 1:
        try:
          state.prevDir = getCurrentDir()
          putEnv("OLDPWD", state.prevDir)
          setCurrentDir(cmdName)
          putEnv("PWD", getCurrentDir())
          result = 0; state.lastExitCode = 0; continue
        except OSError:
          discard
    result = executePipeline(pipeline)
    state.lastExitCode = result
