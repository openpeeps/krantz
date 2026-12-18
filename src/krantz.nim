# A fast ZSH alternative written in Nim
#
# (c) 2026 George Lemon | GPL-v3 License
#          Made by Humans from OpenPeeps
#          https://github.com/georgelemon/krantz

import std/[algorithm, strutils, os, tables]
import boogie/stores/rdbms
import ./krantz/private/noise
import krantz/[config, env, history, parser, executor, policy, prompt, term, types, expansion, chat, llm]

proc executeOneLine(line: string,
    state: var ShellState): tuple[code: int, policyBlocked: bool] =
  ## Executes one already-read command line and returns its exit code.
  ## Shared by the REPL loop, script mode (`-c` / script file), and
  ## ~/.krantzrc processing. Alias expansion happens before parsing;
  ## $? is seeded from the previous line's exit code before expansion.
  let trimmed = line.strip()
  if trimmed.len == 0:
    return (state.lastExitCode, false)
  if isChatCommand(trimmed):
    result.code = handleChatCommand(trimmed)
    state.lastExitCode = result.code
    return
  let aliasExpanded = expandAliases(trimmed, state.aliases)
  let parsed = parseLine(aliasExpanded)
  if state.vars == nil:
    state.vars = newTable[string, string]()
  state.vars["?"] = $state.lastExitCode
  let expanded = expandLine(parsed, state.vars)
  var policyBlocked = false
  block checkPolicy:
    for pipe in expanded.pipelines:
      for cmd in pipe.commands:
        if cmd.args.len == 0: continue
        let policyResult = state.policy.checkArgs(cmd.args)
        if policyResult.kind == prDenied:
          stderr.writeLine policyResult.message
          policyBlocked = true
          break checkPolicy
  if policyBlocked:
    state.lastExitCode = 1
  else:
    state.lastExitCode = executeParsedLine(expanded, state)
  result = (state.lastExitCode, policyBlocked)

proc runShell(scriptLines: seq[string] = @[], scriptMode = false): int =
  loadShellEnv()
  let cfg = loadConfig()
  let engine = newPolicyEngine(cfg)
  var state = ShellState(
    config: cfg,
    policy: engine,
    lastExitCode: 0,
    shouldExit: false,
    prevDir: "",
    vars: newTable[string, string](),
    aliases: newTable[string, string](),
    dirStack: @[]
  )
  var historyList: seq[string] = @[]

  let interactive = if scriptMode: false else: isTerminal(0)

  proc ensureHistory() =
    # History is read once from the store into the in-memory (noise) history so
    # Up/Down navigation can walk it in place. Only opened on first use, keeping
    # non-interactive runs lazy. Each op brackets open/close (see history.nim),
    # so the lock is never held while idle and concurrent shells don't wedge.
    if not state.historyLoaded:
      historyList = loadAllHistory(state)
      if interactive:
        for h in historyList:
          gNoise.historyAdd(h)
      state.historyLoaded = true

  if interactive:
    initTerminal()
    let profilePath = os.getHomeDir() / ".profile"
    if os.fileExists(profilePath):
      discard sourceFile(profilePath)
    # ~/.krantzrc runs in-process (full builtin state) before the first
    # prompt. Unlike `source`, which only captures exported env vars
    # from a delegated shell, rc lines execute through the normal path.
    let rcPath = os.getHomeDir() / ".krantzrc"
    if os.fileExists(rcPath):
      try:
        for rcLine in readFile(rcPath).splitLines():
          discard executeOneLine(rcLine, state)
      except OSError:
        discard
    emitCurrentDir(getCurrentDir())
    ensureHistory()

  var scriptIdx = 0

  while not state.shouldExit:
    let cwd = getCurrentDir()
    if cwd != state.lastCwd:
      state.lastCwd = cwd
      state.cachedBranch = if state.config.prompt.git: getGitBranch() else: ""
      if interactive:
        emitCurrentDir(cwd)

    let promptStr = makePrompt(state.lastExitCode, state.config.prompt, state.cachedBranch)

    var line = ""

    if scriptMode:
      if scriptIdx >= scriptLines.len:
        state.shouldExit = true
        break
      line = scriptLines[scriptIdx]
      inc scriptIdx
    elif interactive:
      let promptStyler = makePromptStyler(state.lastExitCode, state.config.prompt, state.cachedBranch)
      let (success, input) = readLineInput(promptStyler)
      if not success:
        if isShuttingDown():
          echo ""
          state.shouldExit = true
          break
        let kt = gNoise.getKeyType()
        if kt == ktCtrlD:
          echo ""
          state.shouldExit = true
          break
        continue
      line = input
    else:
      stdout.write(promptStr)
      stdout.flushFile()
      try:
        line = stdin.readLine()
      except EOFError:
        echo ""
        state.shouldExit = true
        break

    let trimmed = line.strip()
    if trimmed.len == 0:
      continue

    let runResult = executeOneLine(trimmed, state)
    if not scriptMode and not runResult.policyBlocked:
      let cmdName = trimmed.split()[0]
      if cmdName != "history" and cmdName != "exit":
        ensureHistory()
        if historyList.len == 0 or historyList[^1] != trimmed:
          addHistory(state, trimmed)
          historyList.add(trimmed)
          gNoise.historyAdd(trimmed)
    if not scriptMode and state.config.prompt.git:
      state.cachedBranch = getGitBranch()

  result = state.lastExitCode

proc printUsage() =
  echo "Usage: krantz [command]"
  echo ""
  echo "Commands:"
  echo "  config               Show current configuration"
  echo "  config init          Create default config file"
  echo "  config show          Show current configuration"
  echo "  config deny list     List denied commands"
  echo "  config deny add      <cmd>  Add command to deny list"
  echo "  config deny remove   <cmd>  Remove command from deny list"
  echo "  complete <word...>   Generate shell completions (e.g. complete \"git checkout \")"
  echo "  llm <provider>       Store an LLM provider (address, key, model)"
  echo "  llm list             List configured LLM providers"
  echo "  llm use <provider>   Set the default LLM provider"
  echo "  help                 Show this help"
  echo "  -c <command>         Run command and exit"
  echo "  <script>             Run script file and exit"
  echo ""
  echo "Run without arguments to enter the REPL shell."

proc cmpShortestFirst(a, b: string): int =
  if a.len != b.len: return cmp(a.len, b.len)
  result = cmpIgnoreCase(a, b)
  if result == 0: result = cmp(a, b)

proc doComplete(word: string) =
  # Context-aware form: `krantz complete "git checkout fe"` (or the same
  # words unquoted) completes the last word against the words before it,
  # which is how interactive git branch/subcommand completion is driven.
  # A trailing space means the last word is empty (a fresh argument).
  if word.contains(' '):
    let words = word.splitWhitespace()
    let (ctx, prefix) = if word.endsWith(' ') or word.endsWith('\t'):
        (words, "")
      elif words.len > 1:
        (words[0..^2], words[^1])
      elif words.len == 1:
        (@[], words[0])
      else:
        (@[], "")
    let (handled, gitCands) = gitCompletion(ctx, prefix)
    if handled:
      for c in gitCands:
        echo c
      return
    doComplete(prefix)
    return

  let expanded = word.expandTilde()

  # Phase 2: ends with / → list contents (no trailing slash on dirs)
  if word.endsWith("/"):
    var entries: seq[string]
    try:
      for _, path in walkDir(expanded):
        let entry = path.extractFilename()
        entries.add(word / entry)
    except OSError: discard
    sort(entries, cmpShortestFirst)
    for e in entries:
      echo e
    return

  # Phase 1: exact directory → keep it (no slash) and list same-level siblings
  if dirExists(expanded):
    echo word
    let parent = word.parentDir()
    let basename = word.extractFilename()
    let absParent = if parent.len > 0: parent.expandTilde() else: "."
    var siblings: seq[string]
    try:
      for _, path in walkDir(absParent):
        let name = path.extractFilename()
        if name.toLowerAscii() == basename.toLowerAscii(): continue
        if name.len >= basename.len and name.toLowerAscii()[0..<basename.len] == basename.toLowerAscii():
          let completion = if parent.len > 0: parent / name else: name
          siblings.add(completion)
    except OSError: discard
    if siblings.len > 0:
      sort(siblings, cmpShortestFirst)
      for s in siblings:
        echo s
    return

  # Phase 3: prefix match
  var dir = "."
  var prefix = word
  if word.contains("/") or word.contains("~"):
    dir = word.parentDir()
    prefix = word.extractFilename()
  let absDir = dir.expandTilde()

  var candidates: seq[string]
  try:
    for _, path in walkDir(absDir):
      let name = path.extractFilename()
      if name.len >= prefix.len and name.toLowerAscii()[0..<prefix.len] == prefix.toLowerAscii():
        let completion = if dir != ".": dir / name else: name
        candidates.add(completion)
  except OSError: discard
  if candidates.len > 0:
    sort(candidates, cmpShortestFirst)
    for c in candidates:
      echo c

proc runScriptFile(path: string): int =
  var lines: seq[string] = @[]
  try:
    lines = readFile(path).splitLines()
  except OSError:
    stderr.writeLine "krantz: cannot read script: ", path
    return 1
  runShell(lines, scriptMode = true)

proc dispatchCli(args: seq[string]) =
  if args.len == 0 or args[0] in ["help", "--help", "-h"]:
    printUsage()
    return

  if args[0] in ["-c", "--command"]:
    if args.len < 2:
      stderr.writeLine "usage: krantz -c <command>"
      quit(1)
    quit(runShell(@[args[1]], scriptMode = true))

  case args[0]
  of "config":
    if args.len == 1 or args[1] in ["show", "--show"]:
      printConfig()
    elif args[1] == "init":
      initConfig()
    elif args[1] == "deny":
      if args.len < 3 or args[2] in ["list", "--list"]:
        configDenyList()
      elif args[2] == "add" and args.len >= 4:
        configDenyAdd(args[3])
      elif args[2] == "remove" and args.len >= 4:
        configDenyRemove(args[3])
      else:
        stderr.writeLine "usage: krantz config deny list|add <cmd>|remove <cmd>"
        quit(1)
    else:
      stderr.writeLine "usage: krantz config [init|show|deny]"
      quit(1)
  of "complete":
    if args.len >= 2:
      doComplete(args[1..^1].join(" "))
    else:
      stderr.writeLine "usage: krantz complete <word...>"
      quit(1)
  of "llm":
    if args.len >= 2 and args[1] == "list":
      listProvidersCli()
    elif args.len >= 3 and args[1] == "use":
      useProviderCli(args[2])
    elif args.len == 2:
      let store = openLLMStore()
      if store.isNil:
        stderr.writeLine "krantz: LLM store unavailable"
        quit(1)
      let name = args[1]
      let address = readValue("provider address: ")
      let key = readSecret("api key: ")
      let model = readValue("model id: ")
      saveProvider(store, name, address, key, model)
      store.checkpoint()
      closeLLMStore(store)
      echo "stored LLM provider: ", name
    else:
      stderr.writeLine "usage: krantz llm [<provider>|list|use <provider>]"
      quit(1)
  else:
    if args[0] == "--" and args.len > 1:
      quit(runScriptFile(args[1]))
    if fileExists(args[0]):
      quit(runScriptFile(args[0]))
    stderr.writeLine "krantz: unknown command: ", args[0]
    printUsage()
    quit(1)

when isMainModule:
  let args = commandLineParams()
  if args.len == 0:
    discard runShell()
  else:
    dispatchCli(args)
