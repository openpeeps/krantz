# A fast ZSH alternative written in Nim
#
# (c) 2026 George Lemon | GPL-v3 License
#          Made by Humans from OpenPeeps
#          https://github.com/georgelemon/krantz

import std/[algorithm, os, strutils, tables]
import posix

import ./types
import ./history
import ./term

proc setpgid(pid: Pid, pgid: Pid): cint {.importc, header: "<unistd.h>".}
proc tcsetpgrp(fd: cint, pgid: Pid): cint {.importc, header: "<unistd.h>".}
proc tcgetpgrp(fd: cint): Pid {.importc, header: "<unistd.h>".}

const X_OK = 1.cint

proc isExecutablePath(path: string): bool =
  if path.len == 0 or dirExists(path): return false
  posix.access(path.cstring, X_OK) == 0

proc isLocalExecutable(name: string): bool =
  ## True when `name` (no slash) is an executable regular file in the
  ## current directory, so a locally built binary runs by bare name
  ## (`somebin`) without a leading `./` or `.` in `PATH`.
  if name.len == 0 or name.contains('/'): return false
  isExecutablePath("./" & name)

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

proc nextJobId(state: ShellState): int =
  var id = 1
  while true:
    var used = false
    for job in state.jobs:
      if job.id == id:
        used = true
        break
    if not used: return id
    inc id

proc executePipeline*(pipe: Pipeline, state: ShellState = nil): int =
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
      if i == 0:
        discard setpgid(0, 0)
        if not pipe.background and interactive:
          discard tcsetpgrp(0, getpid())
      if not pipe.background and interactive:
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
      if i == 0:
        pipelinePgid = pid
        discard setpgid(pid, pid)
        if not pipe.background and interactive:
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
    if state != nil and pipelinePgid != 0:
      let jobId = nextJobId(state)
      var cmdlineParts: seq[string] = @[]
      for cmd in cmds:
        cmdlineParts.add(cmd.args.join(" "))
      state.jobs.add(Job(id: jobId, pgid: int(pipelinePgid),
        cmdline: cmdlineParts.join(" | "), state: jsRunning, exitCode: 0))
      echo '[', jobId, "] ", int(pipelinePgid)
    else:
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

proc reapJobs*(state: var ShellState, notify = true) =
  ## Reaps background jobs with WNOHANG|WUNTRACED waits on each job's
  ## process group. Done jobs print a `[N] Done ...` notice (when
  ## `notify`) and are pruned, so long sessions do not accumulate
  ## zombies. Stopped jobs are kept in jsStopped state.
  if state.jobs.len == 0: return
  for idx in 0..<state.jobs.len:
    if state.jobs[idx].state == jsDone: continue
    var stopped = false
    var finished = false
    var code = state.jobs[idx].exitCode
    var status: cint = 0
    while true:
      let r = waitpid(Pid(-state.jobs[idx].pgid), status,
        WNOHANG or WUNTRACED)
      if r == 0: break
      if r < 0:
        if errno == EINTR: continue
        finished = true
        break
      if WIFSTOPPED(status):
        stopped = true
        break
      if WIFEXITED(status):
        code = int(WEXITSTATUS(status))
      elif WIFSIGNALED(status):
        code = 128 + int(WTERMSIG(status))
    if stopped:
      state.jobs[idx].state = jsStopped
    elif finished:
      state.jobs[idx].state = jsDone
      state.jobs[idx].exitCode = code
  var kept: seq[Job] = @[]
  for job in state.jobs:
    if job.state == jsDone:
      if notify:
        echo '[', job.id, "] Done ", job.cmdline
    else:
      kept.add job
  state.jobs = kept

proc removeJobAt(state: var ShellState, idx: int) =
  if idx < 0 or idx >= state.jobs.len: return
  var kept: seq[Job] = @[]
  for i, job in state.jobs:
    if i != idx:
      kept.add job
  state.jobs = kept

proc findJob(state: ShellState, spec: string): int =
  ## Index of the job named by `spec` (`%1`, `1`, `%%`/`%+` or empty for
  ## the most recent, or a commandline prefix), or -1 if there is none.
  if state.jobs.len == 0: return -1
  if spec.len == 0 or spec in ["%", "%%", "%+"]:
    return state.jobs.len - 1
  let stripped = if spec.startsWith("%"): spec[1..^1] else: spec
  if stripped.len == 0 or stripped in ["%", "+"]:
    return state.jobs.len - 1
  var numeric = true
  for c in stripped:
    if not c.isDigit:
      numeric = false
      break
  if numeric:
    let id = parseInt(stripped)
    for idx, job in state.jobs:
      if job.id == id: return idx
    return -1
  for idx, job in state.jobs:
    if job.cmdline.startsWith(stripped):
      return idx
  -1

proc waitJobForeground(state: var ShellState, idx: int):
    tuple[code: int, stopped: bool] =
  ## Brings job `idx` to the foreground (interactive shells) and waits
  ## for it with WUNTRACED, so a stopped job returns 128+SIGTSTP instead
  ## of blocking forever. Completed jobs are marked jsDone for the
  ## caller to remove. Terminal ownership is restored either way.
  let job = state.jobs[idx]
  let interactive = posix.isatty(0) != 0
  if interactive:
    var mask, oldMask, dummy: Sigset
    discard sigemptyset(mask)
    discard sigaddset(mask, SIGTTIN)
    discard sigaddset(mask, SIGTTOU)
    discard sigprocmask(SIG_BLOCK, mask, oldMask)
    discard tcsetpgrp(0, Pid(job.pgid))
    discard sigprocmask(SIG_SETMASK, oldMask, dummy)
  var status: cint = 0
  var r: Pid = 0
  while true:
    r = waitpid(Pid(-job.pgid), status, WUNTRACED)
    if r < 0 and errno == EINTR: continue
    break
  if interactive:
    var mask, oldMask, dummy: Sigset
    discard sigemptyset(mask)
    discard sigaddset(mask, SIGTTIN)
    discard sigaddset(mask, SIGTTOU)
    discard sigprocmask(SIG_BLOCK, mask, oldMask)
    discard tcsetpgrp(0, getpgrp())
    discard sigprocmask(SIG_SETMASK, oldMask, dummy)
    resetTerminalModes()
  if r < 0:
    return (job.exitCode, false)
  if WIFSTOPPED(status):
    state.jobs[idx].state = jsStopped
    return (128 + 20, true)
  var code = 0
  if WIFEXITED(status):
    code = int(WEXITSTATUS(status))
  elif WIFSIGNALED(status):
    code = 128 + int(WTERMSIG(status))
  state.jobs[idx].state = jsDone
  state.jobs[idx].exitCode = code
  (code, false)

const builtinNames = [
  "alias", "unalias", "cd", "pushd", "popd", "dirs", "clear", "command", ":",
  "exit", "logout", "export", "unset", "history", "source", ".", "trash",
  "type", "which", "help", "jobs", "fg", "bg", "wait"
]

proc isBuiltinName(name: string): bool =
  name in builtinNames

proc isVarName(s: string): bool =
  if s.len == 0: return false
  if not (s[0] == '_' or s[0].isAlphaAscii): return false
  for c in s:
    if not (c == '_' or c.isAlphaNumeric): return false
  true

proc findCommandPath(name: string): string =
  ## Resolves `name` the way execution does: explicit path as-is, then
  ## `PATH` (empty element means the current directory, as in execvp),
  ## then an executable in the current directory. Returns "" if unfound.
  if name.len == 0: return ""
  if name.contains('/'):
    if isExecutablePath(name): return name
    return ""
  for dir in getEnv("PATH", "/usr/bin:/bin").split(PathSep):
    let base = if dir.len == 0: "." else: dir
    let cand = base / name
    if isExecutablePath(cand):
      return cand
  if isLocalExecutable(name):
    return "./" & name
  ""

proc describeCommand(state: ShellState, name: string): string =
  if isBuiltinName(name):
    return name & " is a shell builtin"
  if state.aliases != nil and state.aliases.hasKey(name):
    return name & " is aliased to `" & state.aliases[name] & "'"
  let found = findCommandPath(name)
  if found.len > 0:
    return name & " is " & found
  ""

proc changeDir(state: var ShellState, target: string): bool =
  ## Changes directory, updating OLDPWD/PWD and prevDir on success only.
  if target.len == 0: return false
  let prev = getCurrentDir()
  try:
    setCurrentDir(target)
  except OSError:
    return false
  state.prevDir = prev
  putEnv("OLDPWD", prev)
  putEnv("PWD", getCurrentDir())
  true

proc cdTarget(state: var ShellState,
    arg: string): tuple[ok: bool, viaCdpath: bool] =
  ## `cd` target resolution with CDPATH for bare directory names.
  if arg.len == 0 or arg.contains('/') or arg.startsWith("~"):
    return (changeDir(state, arg), false)
  let cdpath = getEnv("CDPATH")
  if cdpath.len > 0:
    for entry in cdpath.split(PathSep):
      let base = if entry.len == 0: "." else: entry.expandTilde()
      let cand = base / arg
      if dirExists(cand):
        let ok = changeDir(state, cand)
        return (ok, ok)
  (changeDir(state, arg), false)

proc dirsLine(state: ShellState): string =
  var parts = @[getCurrentDir()]
  for idx in countdown(state.dirStack.len - 1, 0):
    parts.add state.dirStack[idx]
  parts.join(" ")

proc executeParsedLine*(parsed: ParsedLine, state: var ShellState): int =
  reapJobs(state, notify = posix.isatty(0) != 0)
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

      var cmdName = firstCmd.args[0]
      if firstCmd.args.len > 0:
        if cmdName == "command":
          var ci = 1
          var queryMode = ""
          while ci < firstCmd.args.len and
              firstCmd.args[ci].startsWith("-") and
              firstCmd.args[ci].len > 1:
            if firstCmd.args[ci] in ["-v", "-V"]:
              queryMode = firstCmd.args[ci]
            inc ci
          if queryMode.len > 0:
            if ci >= firstCmd.args.len:
              stderr.writeLine("krantz: command: option requires an argument")
              result = 1; state.lastExitCode = 1; continue
            let target = firstCmd.args[ci]
            if queryMode == "-v":
              if isBuiltinName(target):
                echo target
                result = 0
              elif state.aliases != nil and state.aliases.hasKey(target):
                echo "alias ", target, "='", state.aliases[target], "'"
                result = 0
              else:
                let found = findCommandPath(target)
                if found.len > 0:
                  echo found
                  result = 0
                else:
                  result = 1
            else:
              let desc = describeCommand(state, target)
              if desc.len > 0:
                echo desc
                result = 0
              else:
                stderr.writeLine("krantz: command: " & target & ": not found")
                result = 1
            state.lastExitCode = result
            continue
          if ci < firstCmd.args.len:
            # Execution form: strip `command` and its flags, then fall
            # through so the remaining builtin checks (and finally the
            # pipeline execution) see the real command.
            firstCmd.args = firstCmd.args[ci..^1]
            firstCmd.argQuotes = firstCmd.argQuotes[ci..^1]
            cmdName = firstCmd.args[0]
          else:
            result = 0; state.lastExitCode = 0; continue
        if cmdName == "export":
          if firstCmd.args.len == 1:
            var merged = initTable[string, string]()
            for k, v in os.envPairs():
              merged[k] = v
            if state.vars != nil:
              for k, v in state.vars.pairs:
                if k != "?": merged[k] = v
            var keys: seq[string] = @[]
            for k in merged.keys:
              keys.add k
            sort(keys)
            for k in keys:
              echo k, "=", merged[k]
            result = 0; state.lastExitCode = 0; continue
          var exportError = false
          for i in 1..<firstCmd.args.len:
            let arg = firstCmd.args[i]
            let eq = arg.find('=')
            if eq > 0 and isVarName(arg[0..<eq]):
              let varName = arg[0..<eq]
              let varValue = arg[eq+1..^1]
              putEnv(varName, varValue)
              if state.vars != nil: state.vars[varName] = varValue
            elif isVarName(arg):
              if state.vars != nil and state.vars.hasKey(arg):
                putEnv(arg, state.vars[arg])
            else:
              stderr.writeLine("krantz: export: `" & arg &
                "': not a valid identifier")
              exportError = true
          result = if exportError: 1 else: 0
          state.lastExitCode = result; continue
        if cmdName == "unset":
          for i in 1..<firstCmd.args.len:
            let varName = firstCmd.args[i]
            state.vars.del(varName)
            delEnv(varName)
          result = 0; state.lastExitCode = 0; continue
        if cmdName == ":":
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "clear":
          stdout.write("\x1b[H\x1b[2J\x1b[3J")
          stdout.flushFile()
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "help":
          echo "krantz builtins: alias unalias cd pushd popd dirs clear command :"
          echo "  exit logout export unset history source . trash type which help"
          echo "CLI: krantz config | complete | llm | help, plus krantz -c <cmd> and krantz <script>"
          echo "Keys: TAB completion (Shift-TAB reverse), Ctrl-R history search, Ctrl-L clear, Ctrl-D exit"
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "alias":
          if state.aliases == nil:
            state.aliases = newTable[string, string]()
          if firstCmd.args.len == 1:
            var names: seq[string] = @[]
            for k in state.aliases.keys:
              names.add k
            sort(names)
            for n in names:
              echo "alias ", n, "='", state.aliases[n], "'"
          else:
            var hadError = false
            var ai = 1
            while ai < firstCmd.args.len:
              let arg = firstCmd.args[ai]
              let eq = arg.find('=')
              if eq > 0:
                var body = arg[eq+1..^1]
                if body.len == 0 and ai + 1 < firstCmd.args.len:
                  inc ai
                  body = firstCmd.args[ai]
                state.aliases[arg[0..<eq]] = body
              elif state.aliases.hasKey(arg):
                echo "alias ", arg, "='", state.aliases[arg], "'"
              else:
                stderr.writeLine("krantz: alias: " & arg & ": not found")
                hadError = true
              inc ai
            result = if hadError: 1 else: 0
            state.lastExitCode = result; continue
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "unalias":
          var hadError = false
          for i in 1..<firstCmd.args.len:
            let arg = firstCmd.args[i]
            if arg == "-a":
              if state.aliases != nil:
                state.aliases.clear()
            elif state.aliases != nil and state.aliases.hasKey(arg):
              state.aliases.del(arg)
            else:
              stderr.writeLine("krantz: unalias: " & arg & ": not found")
              hadError = true
          result = if hadError: 1 else: 0
          state.lastExitCode = result; continue
        if cmdName == "type":
          var hadError = false
          var typeOnly = false
          for i in 1..<firstCmd.args.len:
            let arg = firstCmd.args[i]
            if arg.startsWith("-") and arg.len > 1:
              if arg == "-t": typeOnly = true
              continue
            if typeOnly:
              if isBuiltinName(arg):
                echo "builtin"
              elif state.aliases != nil and state.aliases.hasKey(arg):
                echo "alias"
              elif findCommandPath(arg).len > 0:
                echo "file"
              else:
                stderr.writeLine("krantz: type: " & arg & ": not found")
                hadError = true
            else:
              let desc = describeCommand(state, arg)
              if desc.len > 0:
                echo desc
              else:
                stderr.writeLine("krantz: type: " & arg & ": not found")
                hadError = true
          result = if hadError: 1 else: 0
          state.lastExitCode = result; continue
        if cmdName == "which":
          var hadError = false
          for i in 1..<firstCmd.args.len:
            let arg = firstCmd.args[i]
            if arg.startsWith("-") and arg.len > 1:
              continue
            let found = findCommandPath(arg)
            if found.len > 0:
              echo found
            else:
              stderr.writeLine("krantz: which: " & arg & ": not found in PATH")
              hadError = true
          result = if hadError: 1 else: 0
          state.lastExitCode = result; continue
        if cmdName == "pushd":
          if firstCmd.args.len == 1:
            if state.dirStack.len == 0:
              stderr.writeLine("krantz: pushd: no other directory")
              result = 1; state.lastExitCode = 1; continue
            let prev = getCurrentDir()
            let target = state.dirStack[^1]
            if changeDir(state, target):
              state.dirStack[^1] = prev
              echo dirsLine(state)
              result = 0
            else:
              stderr.writeLine("krantz: pushd: " & target &
                ": No such file or directory")
              result = 1
          else:
            let prev = getCurrentDir()
            let (ok, _) = cdTarget(state, firstCmd.args[1])
            if ok:
              state.dirStack.add prev
              echo dirsLine(state)
              result = 0
            else:
              stderr.writeLine("krantz: pushd: " & firstCmd.args[1] &
                ": No such file or directory")
              result = 1
          state.lastExitCode = result; continue
        if cmdName == "popd":
          if state.dirStack.len == 0:
            stderr.writeLine("krantz: popd: directory stack empty")
            result = 1; state.lastExitCode = 1; continue
          let target = state.dirStack[^1]
          if changeDir(state, target):
            state.dirStack.setLen(state.dirStack.len - 1)
            echo dirsLine(state)
            result = 0
          else:
            stderr.writeLine("krantz: popd: " & target &
              ": No such file or directory")
            result = 1
          state.lastExitCode = result; continue
        if cmdName == "dirs":
          echo dirsLine(state)
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "jobs":
          reapJobs(state, notify = false)
          for job in state.jobs:
            let stateStr = if job.state == jsStopped: "Stopped" else: "Running"
            echo '[', job.id, "] ", job.pgid, " ", stateStr, " ",
              job.cmdline, " &"
          result = 0; state.lastExitCode = 0; continue
        if cmdName == "fg":
          reapJobs(state, notify = false)
          let spec = if firstCmd.args.len > 1: firstCmd.args[1] else: ""
          let idx = findJob(state, spec)
          if idx < 0:
            stderr.writeLine("krantz: fg: no such job" &
              (if spec.len > 0: ": " & spec else: ""))
            result = 1; state.lastExitCode = 1; continue
          echo state.jobs[idx].cmdline
          let (fgCode, fgStopped) = waitJobForeground(state, idx)
          if not fgStopped:
            removeJobAt(state, idx)
          result = fgCode; state.lastExitCode = fgCode; continue
        if cmdName == "bg":
          reapJobs(state, notify = false)
          var bgSpecs: seq[string] = @[]
          if firstCmd.args.len == 1:
            bgSpecs.add ""
          else:
            for i in 1..<firstCmd.args.len:
              bgSpecs.add firstCmd.args[i]
          var bgError = false
          for spec in bgSpecs:
            let idx = findJob(state, spec)
            if idx < 0:
              stderr.writeLine("krantz: bg: no such job" &
                (if spec.len > 0: ": " & spec else: ""))
              bgError = true
              continue
            if state.jobs[idx].state == jsRunning:
              stderr.writeLine("krantz: bg: job " &
                $state.jobs[idx].id & " already in background")
              bgError = true
              continue
            discard kill(Pid(-state.jobs[idx].pgid), SIGCONT)
            state.jobs[idx].state = jsRunning
            echo '[', state.jobs[idx].id, "] ", state.jobs[idx].cmdline, " &"
          result = if bgError: 1 else: 0
          state.lastExitCode = result; continue
        if cmdName == "wait":
          reapJobs(state, notify = false)
          var waitCode = 0
          if firstCmd.args.len > 1:
            for i in 1..<firstCmd.args.len:
              let spec = firstCmd.args[i]
              let idx = findJob(state, spec)
              if idx < 0:
                stderr.writeLine("krantz: wait: no such job: " & spec)
                waitCode = 1
                continue
              let (code, stopped) = waitJobForeground(state, idx)
              if stopped:
                waitCode = code
              else:
                removeJobAt(state, idx)
                waitCode = code
          else:
            while state.jobs.len > 0:
              let (code, stopped) = waitJobForeground(state, 0)
              if stopped:
                waitCode = code
                break
              removeJobAt(state, 0)
              waitCode = code
          result = waitCode; state.lastExitCode = waitCode; continue
        if cmdName in ["exit", "logout"]:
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
          if changeDir(state, cmdName):
            result = 0; state.lastExitCode = 0; continue
        if cmdName == "cd":
          if firstCmd.args.len == 1:
            if changeDir(state, getHomeDir()):
              result = 0
            else:
              stderr.writeLine("krantz: cd: cannot reach home directory")
              result = 1
          elif firstCmd.args[1] == "-":
            if state.prevDir.len == 0:
              stderr.writeLine("krantz: cd: OLDPWD not set")
              result = 1
            elif changeDir(state, state.prevDir):
              echo getCurrentDir()
              result = 0
            else:
              stderr.writeLine("krantz: cd: " & state.prevDir &
                ": No such file or directory")
              result = 1
          else:
            let (ok, viaCdpath) = cdTarget(state, firstCmd.args[1])
            if ok:
              if viaCdpath:
                echo getCurrentDir()
              result = 0
            else:
              stderr.writeLine("krantz: cd: " & firstCmd.args[1] & ": No such file or directory")
              result = 1
          state.lastExitCode = result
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
        if changeDir(state, cmdName):
          result = 0; state.lastExitCode = 0; continue
    result = executePipeline(pipeline, state)
    state.lastExitCode = result
