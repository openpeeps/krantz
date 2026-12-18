# A fast ZSH alternative written in Nim
#
# (c) 2026 George Lemon | GPL-v3 License
#          Made by Humans from OpenPeeps
#          https://github.com/georgelemon/krantz

import std/[algorithm, os, posix, sets, strutils, terminal, termios]
import openparser/fuzzy
import ./private/noise
import ./private/noise/posixio as noiseio

const TIOCGWINSZ = 0x40087468

type Winsize {.importc: "struct winsize", header: "<sys/ioctl.h>".} = object
  ws_row: cushort
  ws_col: cushort
  ws_xpixel: cushort
  ws_ypixel: cushort

proc ioctl(fd: cint; req: culong; arg: pointer): cint {.importc, header: "<sys/ioctl.h>".}

proc terminalWidth*(): int =
  var w: Winsize
  if ioctl(0, TIOCGWINSZ, addr(w)) == 0 and w.ws_col > 0.cushort:
    result = int(w.ws_col)
  else:
    result = 80

proc visibleLength*(s: string): int =
  var i = 0
  while i < s.len:
    if s[i] == '\x1b':
      inc i
      if i < s.len and s[i] == '[':
        inc i
        while i < s.len and s[i] notin {'A'..'Z', 'a'..'z'}:
          inc i
        if i < s.len: inc i
      elif i < s.len:
        inc i
    else:
      inc result
      inc i
      if i > 0 and s[i-1].ord >= 0xC2:
        while i < s.len and s[i].ord >= 0x80 and s[i].ord <= 0xBF:
          inc i

proc isTerminal*(fd: cint): bool =
  posix.isatty(fd) != 0

var gNoise*: Noise

const X_OK = 1.cint

proc hiddenFor(prefix: string, name: string): bool =
  name.len > 0 and name[0] == '.' and (prefix.len == 0 or prefix[0] != '.')

proc cmpShortestFirst*(a, b: string): int =
  ## Shortest candidate wins; ties break alphabetically (case-insensitive,
  ## then case-sensitive for full determinism).
  if a.len != b.len: return cmp(a.len, b.len)
  result = cmpIgnoreCase(a, b)
  if result == 0: result = cmp(a, b)

proc cmpCompletion(a, b: tuple[path: string, isDir: bool]): int =
  ## Sort helper for dir-aware candidate lists (slashless paths).
  cmpShortestFirst(a.path, b.path)

proc splitCompletionKeep(text: string): tuple[keep, core: string] =
  ## Splits a completion word into a literal prefix (`keep`, re-attached to
  ## every candidate) and the part actually matched against the filesystem
  ## (`core`). This keeps `--opt=value` suffixes and redirection targets
  ## (`>`, `>>`, `<`, `&>`, `2>`) completable now that `=<>...` are word
  ## characters (zsh WORDCHARS): only `core` drives prefix/fuzzy matching
  ## and directory walks, while candidates are emitted as `keep & match`.
  var rest = text
  var keep = ""
  let rl = redirPrefixLen(text)
  if rl > 0:
    keep = text[0 ..< rl]
    rest = if rl < text.len: text[rl .. ^1] else: ""
  if rest.len == 0:
    return (keep, rest)
  let eq = rest.rfind('=')
  if eq >= 0:
    keep = keep & rest[0 .. eq]
    rest = rest[eq + 1 .. ^1]
  (keep, rest)

proc addCandidates(self: var Noise, text: string, dirsOnly: bool): int =
  # Only `core` is matched against the filesystem; `keep` (redirection
  # operators, `name=` prefixes) is prepended back onto every candidate.
  let (keep, core) = splitCompletionKeep(text)
  let expanded = core.expandTilde()

  # Phase 2: core ends with "/" → list directory contents.
  # Children complete without a trailing slash; TAB cycles them at
  # this level, typing "/" descends further.
  if core.endsWith("/"):
    var entries: seq[tuple[path: string, isDir: bool]]
    try:
      for kind, path in walkDir(expanded):
        let entry = path.extractFilename()
        if hiddenFor("", entry): continue
        if kind in {pcDir, pcLinkToDir}:
          entries.add((keep & (core / entry), true))
        elif not dirsOnly:
          entries.add((keep & (core / entry), false))
    except OSError:
      discard
    sort(entries, cmpCompletion)
    for e in entries:
      self.addCompletion(e.path, e.isDir)
    return entries.len

  # Phase 1: core matches an exact directory → keep it (no slash, so TAB
  # stays at this level) and offer same-level siblings after it.
  if dirExists(expanded):
    var count = 0
    self.addCompletion(text, true)
    inc count
    let parent = core.parentDir()
    let basename = core.extractFilename()
    let absParent = if parent.len > 0: parent.expandTilde() else: "."
    var siblings: seq[tuple[path: string, isDir: bool]]
    try:
      for kind, path in walkDir(absParent):
        let name = path.extractFilename()
        if hiddenFor(basename, name): continue
        if name.toLowerAscii() == basename.toLowerAscii(): continue
        if name.len >= basename.len and name.toLowerAscii()[0..<basename.len] == basename.toLowerAscii():
          let completion = keep & (if parent.len > 0: parent / name else: name)
          if kind in {pcDir, pcLinkToDir}:
            siblings.add((completion, true))
          elif not dirsOnly:
            siblings.add((completion, false))
    except OSError:
      discard
    if siblings.len > 0:
      sort(siblings, cmpCompletion)
      for s in siblings:
        self.addCompletion(s.path, s.isDir)
        inc count
    return count

  # Phase 3: prefix match (dirs complete without trailing slash)
  var dir = "."
  var prefix = core
  if core.contains("/") or core.contains("~"):
    dir = core.parentDir()
    prefix = core.extractFilename()

  var candidates: seq[tuple[path: string, isDir: bool]]
  let absDir = dir.expandTilde()
  try:
    for kind, path in walkDir(absDir):
      let name = path.extractFilename()
      if hiddenFor(prefix, name): continue
      if name.len >= prefix.len and name.toLowerAscii()[0..<prefix.len] == prefix.toLowerAscii():
        let completion = keep & (if dir != ".": dir / name else: name)
        if kind in {pcDir, pcLinkToDir}:
          candidates.add((completion, true))
        elif not dirsOnly:
          candidates.add((completion, false))
  except OSError:
    discard
  if candidates.len > 0:
    sort(candidates, cmpCompletion)
    for c in candidates:
      self.addCompletion(c.path, c.isDir)
    result = candidates.len
  elif prefix.len > 0:
    # Phase 4: fuzzy match fallback (openparser/fuzzy, score order kept)
    var haystack: seq[string]
    try:
      for kind, path in walkDir(absDir):
        let name = path.extractFilename()
        if hiddenFor("", name): continue
        if dirsOnly and kind notin {pcDir, pcLinkToDir}: continue
        haystack.add(name)
    except OSError:
      discard
    if haystack.len > 0:
      let matches = fuzzySearch(prefix, haystack, FuzzyOptions(limit: 10))
      for m in matches:
        let name = m.text
        let completion = keep & (if dir != ".": dir / name else: name)
        if dirExists(absDir / name):
          self.addCompletion(completion, true)
        elif not dirsOnly:
          self.addCompletion(completion)
      result = matches.len

const shellBuiltins = [
  "alias", "unalias", "cd", "pushd", "popd", "dirs", "clear", "command", ":",
  "echo", "env", "exit", "logout", "export", "help", "history", "kill",
  "pwd", "source", ".", "trash", "type", "which", "unset",
  "jobs", "fg", "bg", "wait"
]

var gCommandCache = ""
var gCommandNames: seq[string]

proc buildCommandCache() =
  let path = getEnv("PATH")
  if gCommandCache == path: return
  gCommandCache = path
  gCommandNames.setLen(0)
  var seen = initHashSet[string]()
  for dir in path.split(PathSep):
    if dir.len == 0: continue
    try:
      for kind, file in walkDir(dir):
        if kind notin {pcFile, pcLinkToFile}: continue
        let name = file.extractFilename()
        if name.len == 0 or name[0] == '.': continue
        if posix.access(file.cstring, X_OK) != 0: continue
        if seen.containsOrIncl(name): continue
        gCommandNames.add name
    except OSError:
      discard

proc commandCandidates(prefix: string): seq[string] =
  buildCommandCache()
  let lower = prefix.toLowerAscii()
  for b in shellBuiltins:
    if b.len >= prefix.len and b.toLowerAscii()[0..<prefix.len] == lower:
      result.add b
  for name in gCommandNames:
    if name.len >= prefix.len and name.toLowerAscii()[0..<prefix.len] == lower:
      if result.find(name) < 0:
        result.add name
  # Executables in the current directory run by bare name (see the `execvp`
  # fallback in executor.nim), so completing the first word offers them too.
  # Scanned per call because the working directory changes with `cd`.
  try:
    for kind, file in walkDir("."):
      if kind notin {pcFile, pcLinkToFile}: continue
      let name = file.extractFilename()
      if hiddenFor(prefix, name): continue
      if name.len < prefix.len or
          name.toLowerAscii()[0..<prefix.len] != lower: continue
      if posix.access(file.cstring, X_OK) != 0: continue
      if result.find(name) < 0:
        result.add name
  except OSError:
    discard
  sort(result, cmpShortestFirst)

# --------------------------------------------------------------------------- #
# git completion
# --------------------------------------------------------------------------- #
#
# Context-aware completion for `git`, driven from completeCallback (and by
# `krantz complete`) through the exported `gitCompletion` proc: completing a
# subcommand (`git che<TAB>`), a branch/tag/ref where one is expected
# (`git checkout fe<TAB>`, `git switch <TAB>`), a remote or branch for
# push/pull/fetch, or a flag when the word starts with `-`. Anything else
# (paths after `--`, `git add` targets, non-git commands) reports
# `handled = false` so the caller falls back to file completion.

const gitSubcommands = [
  "add", "am", "archive", "bisect", "branch", "bundle", "checkout",
  "cherry-pick", "clean", "clone", "commit", "diff", "fetch", "gc",
  "grep", "init", "log", "merge", "mv", "pull", "push", "rebase",
  "reset", "restore", "revert", "rm", "show", "stash", "status",
  "switch", "tag", "worktree"
]

const gitGlobalFlags = [
  "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--no-pager",
  "--paginate", "--version", "--help"
]

# Global options that consume the following word as their value.
const gitGlobalValueOpts = ["-C", "-c", "--git-dir", "--work-tree",
  "--namespace", "--super-prefix", "--config-env"]

proc prefixMatches(candidates: openArray[string], prefix: string): seq[string] =
  let lower = prefix.toLowerAscii()
  for c in candidates:
    if c.len >= prefix.len and c.toLowerAscii()[0..<prefix.len] == lower:
      result.add c
  sort(result, cmpShortestFirst)

proc runGit(args: openArray[string]): string =
  ## Runs `git <args>` in the current directory, capturing stdout. Stdin and
  ## stderr go to /dev/null so a completion probe never steals terminal
  ## input or prints outside a repository. Returns "" on any failure
  ## (git missing, not a repository, ...).
  var pipefds: array[2, cint]
  if posix.pipe(pipefds) != 0: return ""
  let pid = fork()
  if pid < 0:
    discard close(pipefds[0]); discard close(pipefds[1])
    return ""
  if pid == 0:
    discard close(pipefds[0])
    let nullIn = posix.open("/dev/null".cstring, O_RDONLY)
    if nullIn >= 0:
      discard dup2(nullIn, 0); discard close(nullIn)
    let nullErr = posix.open("/dev/null".cstring, O_WRONLY)
    if nullErr >= 0:
      discard dup2(nullErr, 2); discard close(nullErr)
    discard dup2(pipefds[1], 1)
    discard close(pipefds[1])
    var argvSeq = @["git"]
    for a in args: argvSeq.add(a)
    let argv = cast[cstringArray](alloc0(sizeof(cstring) * (argvSeq.len + 1)))
    for idx, a in argvSeq:
      argv[idx] = cstring(a)
    discard execvp("git".cstring, argv)
    quit(1)
  discard close(pipefds[1])
  var buf: array[4096, char]
  var output = ""
  while true:
    let n = posix.read(pipefds[0], buf[0].addr, 4096)
    if n <= 0: break
    for j in 0..<int(n): output.add(buf[j])
  discard close(pipefds[0])
  var status: cint = 0
  discard waitpid(pid, status, 0)
  if WIFEXITED(status) and WEXITSTATUS(status) == 0:
    result = output

proc gitRefNames(kind: string, probeArgs: seq[string]): seq[string] =
  ## Branch, tag and remote-branch names (`kind`: "branches", "tags", "all")
  ## as `git for-each-ref` reports them: local branches bare, remote
  ## branches as `origin/main`, tags bare. Duplicates (a tag and a branch
  ## sharing a name) are collapsed; remote HEAD pointers are dropped.
  ## `probeArgs` carries the user's global `-C`/`--git-dir`/`--work-tree`
  ## options so refs come from the repository the command will act on.
  var args = probeArgs
  args.add "for-each-ref"
  args.add "--format=%(refname:short)"
  case kind
  of "branches":
    args.add "refs/heads/"
  of "tags":
    args.add "refs/tags/"
  else:
    args.add "refs/heads/"
    args.add "refs/remotes/"
    args.add "refs/tags/"
  var seen = initHashSet[string]()
  for line in runGit(args).splitLines():
    let name = line.strip()
    if name.len == 0: continue
    if name == "HEAD" or name.endsWith("/HEAD"): continue
    if seen.containsOrIncl(name): continue
    result.add name

proc gitRemoteNames(probeArgs: seq[string]): seq[string] =
  var args = probeArgs
  args.add "remote"
  for line in runGit(args).splitLines():
    let name = line.strip()
    if name.len > 0 and result.find(name) < 0:
      result.add name

proc refCandidates(prefix, kind: string, fuzzy: bool,
    probeArgs: seq[string]): seq[string] =
  ## Refs matching `prefix` (shortest first). When nothing matches by
  ## prefix and `fuzzy` is set, falls back to fuzzy matching like file
  ## completion does (`git checkout feture<TAB>` -> `feature`).
  let all = gitRefNames(kind, probeArgs)
  result = prefixMatches(all, prefix)
  if result.len == 0 and fuzzy and prefix.len > 0 and all.len > 0:
    for m in fuzzySearch(prefix, all, FuzzyOptions(limit: 10)):
      result.add m.text

proc refsOrFallback(prefix, kind: string, fuzzy: bool,
    probeArgs: seq[string]): tuple[handled: bool, candidates: seq[string]] =
  ## Mixed ref/path positions (`git log`, `git diff`): offer refs when the
  ## prefix matches one, otherwise defer to file completion.
  let cands = refCandidates(prefix, kind, fuzzy, probeArgs)
  if cands.len > 0: (true, cands) else: (false, @[])

proc gitFlagCandidates(sub, prefix: string): seq[string] =
  var flags = @["-h", "--help", "--"]
  case sub
  of "checkout", "switch":
    flags = @["-h", "--help", "-b", "-B", "-c", "-C", "-f", "--force", "-q",
      "--quiet", "--detach", "--track", "--no-track", "--orphan", "-m",
      "--merge", "--ignore-other-worktrees", "--"]
    if sub in ["checkout", "switch"]: flags.add "-"
  of "merge":
    flags = @["-h", "--help", "--no-ff", "--ff-only", "--ff", "-s",
      "--squash", "--abort", "--continue", "-m", "--edit", "--no-edit"]
  of "rebase":
    flags = @["-h", "--help", "--onto", "-i", "--interactive", "--abort",
      "--continue", "--skip", "--root", "-f", "--force"]
  of "branch":
    flags = @["-h", "--help", "-a", "--all", "-r", "--remotes", "-d",
      "--delete", "-D", "-m", "--move", "-M", "-c", "--copy", "-C", "-l",
      "--list", "-f", "--force", "-u", "--set-upstream-to",
      "--show-current", "--contains", "--merged", "--no-merged"]
  of "tag":
    flags = @["-h", "--help", "-a", "-m", "-F", "-s", "-u", "-d", "--delete",
      "-l", "--list", "-f", "--force", "--contains", "--sort"]
  of "log", "show", "diff":
    flags = @["-h", "--help", "--oneline", "-n", "--stat", "--patch", "-p",
      "--all", "--graph", "--decorate", "--follow", "--"]
  of "push", "pull", "fetch":
    flags = @["-h", "--help", "-f", "--force", "-u", "--set-upstream",
      "--tags", "--dry-run", "--prune", "-v", "--verbose", "--all"]
  of "commit":
    flags = @["-h", "--help", "-m", "--message", "-a", "--all", "--amend",
      "-q", "--quiet", "--allow-empty", "-S", "--gpg-sign"]
  of "add":
    flags = @["-h", "--help", "-A", "--all", "-u", "--update", "-n",
      "--dry-run", "-f", "--force", "-p", "--patch"]
  else:
    discard
  result = prefixMatches(flags, prefix)

proc isAssignmentWord(word: string): bool =
  let eq = word.find('=')
  if eq <= 0: return false
  if not (word[0] == '_' or word[0].isAlphaAscii): return false
  for c in word[0..<eq]:
    if not (c == '_' or c.isAlphaNumeric): return false
  true

proc flagTakesValue(tok: string): bool =
  ## Flags (common to the subcommands completed here) that consume the
  ## following word as their value, so it is not counted as a positional.
  if tok.contains('='): return false
  tok in ["-m", "-F", "-n", "-u", "-s", "-S", "-C", "-o", "-j", "--message",
    "--file", "--source", "--strategy", "--author", "--date", "--depth",
    "--jobs", "--filter", "--origin", "--branch", "--pathspec-from-file",
    "--config", "--gpg-sign", "--onto", "--set-upstream-to", "--upstream",
    "--conflict"]

proc hasCreationFlag(rest: openArray[string], sub: string): bool =
  ## `git checkout -b/-B/--orphan`, `git switch -c/-C/--create`: the next
  ## word names a NEW branch, so existing-branch completion must not fire.
  for tok in rest:
    if tok == "--": break
    if sub == "checkout" and tok == "--orphan": return true
    if sub == "switch" and tok in ["--create", "--force-create"]: return true
    if tok.startsWith("-") and not tok.startsWith("--") and tok.len > 1:
      let chars = tok[1..^1]
      if sub == "checkout" and chars.contains({'b', 'B'}): return true
      if sub == "switch" and chars.contains({'c', 'C'}): return true
  false

proc gitCompletion*(wordsBefore: seq[string], prefix: string):
    tuple[handled: bool, candidates: seq[string]] =
  ## Decides git-aware completion for the word `prefix` given the words
  ## before it on the command line. `handled = false` means "not a git
  ## context" (or a path context): the caller uses file completion instead.
  ## Words come from whitespace splitting (as in completeCallback), so
  ## quoted arguments containing spaces are approximated.
  var segStart = 0
  for idx, w in wordsBefore:
    if w in ["|", ";", "&&", "||", "&"]:
      segStart = idx + 1
  var seg = if segStart < wordsBefore.len: wordsBefore[segStart..^1] else: @[]
  var i = 0
  while i < seg.len:
    if seg[i] in ["sudo", "env", "command", "exec"] or
        isAssignmentWord(seg[i]):
      inc i
    else:
      break
  if i >= seg.len: return (false, @[])
  seg = seg[i..^1]
  if seg[0].extractFilename() != "git": return (false, @[])

  # Completing the value of a global option (`git -C <TAB>`): a path, so
  # let the caller's file completion handle it.
  if seg.len > 1 and seg[^1] in gitGlobalValueOpts:
    return (false, @[])

  var j = 1
  while j < seg.len and seg[j].startsWith("-") and seg[j] != "--":
    if seg[j] in gitGlobalValueOpts and not seg[j].contains('='):
      j += 2
    else:
      inc j
  if j >= seg.len:
    # Subcommand position.
    if prefix.startsWith("-"):
      return (true, prefixMatches(gitGlobalFlags, prefix))
    return (true, prefixMatches(gitSubcommands, prefix))

  let sub = seg[j]
  let rest = if j + 1 < seg.len: seg[j+1..^1] else: @[]
  if prefix.startsWith("-"):
    return (true, gitFlagCandidates(sub, prefix))

  # Probe arguments carrying the user's global repository options, so ref
  # probes (`for-each-ref`, `remote`) report on the same repository the
  # command will act on: `git -C <dir> checkout <TAB>`.
  var probeArgs: seq[string] = @[]
  var p = 1
  while p < j:
    let tok = seg[p]
    if tok in ["-C", "--git-dir", "--work-tree"] and p + 1 < j:
      probeArgs.add tok
      probeArgs.add seg[p+1].expandTilde()
      p += 2
    elif tok.startsWith("--git-dir="):
      probeArgs.add "--git-dir=" &
        tok["--git-dir=".len..^1].expandTilde()
      inc p
    elif tok.startsWith("--work-tree="):
      probeArgs.add "--work-tree=" &
        tok["--work-tree=".len..^1].expandTilde()
      inc p
    elif tok.startsWith("-C") and tok.len > 2:
      probeArgs.add "-C" & tok[2..^1].expandTilde()
      inc p
    else:
      inc p

  # Upstream value position: `git branch -u <TAB>`,
  # `git restore --source <TAB>`.
  if rest.len > 0 and rest[^1] in ["-u", "--set-upstream-to", "--source"] and
      sub in ["branch", "restore"]:
    return (true, refCandidates(prefix, "all", fuzzy = true, probeArgs))

  # The word being completed is the value of a preceding flag
  # (`git merge -m <TAB>`, `git log -n <TAB>`): refs are not valid values
  # here, so offer nothing rather than a misleading branch name.
  if rest.len > 0 and flagTakesValue(rest[^1]) and
      sub in ["checkout", "switch", "merge", "rebase", "log", "show",
        "diff", "reset", "restore", "branch", "tag", "push", "pull",
        "fetch", "cherry-pick", "revert"]:
    return (true, @[])

  var positionals: seq[string] = @[]
  var sawDoubleDash = false
  var k = 0
  while k < rest.len:
    let tok = rest[k]
    if sawDoubleDash:
      positionals.add tok; inc k
    elif tok == "--":
      sawDoubleDash = true; inc k
    elif tok.startsWith("-") and tok.len > 1:
      if flagTakesValue(tok) and k + 1 < rest.len:
        k += 2
      else:
        inc k
    else:
      positionals.add tok; inc k

  case sub
  of "checkout", "switch":
    if sawDoubleDash:
      return (false, @[])                  # paths: `git checkout -- <path>`
    if hasCreationFlag(rest, sub):
      return (true, @[])                   # naming a new branch: no offers
    if positionals.len == 0:
      return (true, refCandidates(prefix, "all", fuzzy = true, probeArgs))
    return (false, @[])                    # after the branch: paths
  of "merge", "rebase", "cherry-pick", "revert":
    if sawDoubleDash:
      return (false, @[])
    return (true, refCandidates(prefix, "all", fuzzy = true, probeArgs))
  of "log", "show", "diff", "reset", "restore":
    if sawDoubleDash:
      return (false, @[])
    if positionals.len == 0:
      return refsOrFallback(prefix, "all", fuzzy = false, probeArgs)
    return (false, @[])
  of "branch":
    if sawDoubleDash:
      return (true, @[])
    var deleting = false
    var moving = false
    for tok in rest:
      if tok in ["-d", "-D", "--delete"]: deleting = true
      if tok in ["-m", "--move", "-M"]: moving = true
      if tok.startsWith("-") and not tok.startsWith("--") and tok.len > 1:
        if tok[1..^1].contains({'d', 'D'}): deleting = true
        if tok[1..^1].contains({'m', 'M'}): moving = true
    if deleting:
      return (true, refCandidates(prefix, "branches", fuzzy = true, probeArgs))
    if moving and positionals.len == 0:
      return (true, refCandidates(prefix, "branches", fuzzy = true, probeArgs))
    return (true, @[])                     # plain position names a new branch
  of "tag":
    if sawDoubleDash:
      return (true, @[])
    for tok in rest:
      if tok in ["-d", "--delete"] or
          (tok.startsWith("-") and not tok.startsWith("--") and tok.len > 1 and
           tok[1] == 'd'):
        return (true, refCandidates(prefix, "tags", fuzzy = true, probeArgs))
    return (true, @[])                     # plain position names a new tag
  of "push", "pull", "fetch":
    if positionals.len == 0:
      var remotes = gitRemoteNames(probeArgs)
      remotes.add "."
      var cands = prefixMatches(remotes, prefix)
      if cands.len == 0 and prefix.len > 0:
        for m in fuzzySearch(prefix, remotes, FuzzyOptions(limit: 10)):
          cands.add m.text
      return (true, cands)
    let kind = if sub == "push": "branches" else: "all"
    return (true, refCandidates(prefix, kind, fuzzy = true, probeArgs))
  else:
    return (false, @[])

proc unescapeWord(word: string): string =
  var i = 0
  while i < word.len:
    if word[i] == '\\' and i + 1 < word.len:
      inc i
      result.add(word[i])
    else:
      result.add(word[i])
    inc i

proc completeCallback(self: var Noise, text: string): int =
  let fullLine = self.getLine()
  let words = fullLine.splitWhitespace()
  let firstWord = if words.len > 0: words[0] else: ""
  let word = text.unescapeWord()

  # Words before the one being completed. With a non-empty word the last
  # whitespace-separated token is that word (completion is normally at the
  # end of the line); with an empty word (just past a space) every token
  # precedes it.
  var wordsBefore = words
  if word.len > 0 and wordsBefore.len > 0:
    wordsBefore = if wordsBefore.len > 1: wordsBefore[0..^2] else: @[]

  let isFirstWord = wordsBefore.len == 0
  let cdArg = firstWord == "cd" and not isFirstWord

  if isFirstWord:
    if word.len == 0: return 0
    if word.contains("/"):
      result = self.addCandidates(word, dirsOnly = false)
    else:
      let cmds = commandCandidates(word)
      for name in cmds:
        self.addCompletion(name)
      result = cmds.len
  else:
    let (handled, gitCands) = gitCompletion(wordsBefore, word)
    if handled:
      for name in gitCands:
        self.addCompletion(name)
      result = gitCands.len
    else:
      result = self.addCandidates(word, dirsOnly = cdArg)

proc resetTerminalModes*() =
  # NOTE: do not disable mouse tracking (1000/1002/1003/1006) here — that mode
  # is terminal-global and disabling it breaks apps krantz runs inside of
  # (e.g. an embedded terminal in a TUI). Leftover mouse events are ignored
  # by the input layer instead.
  stdout.write("\e[?1004l\e[?2004l\e[?25h\e[?7h")
  stdout.flushFile()

proc drainStdin*() =
  var buf: array[256, char]
  var s: TFdSet
  var tv: Timeval
  tv.tv_sec = 0.Time; tv.tv_usec = 0
  let fd = getFileHandle(stdin)

  var oldTermios, rawTermios: Termios
  var drained = false
  if fd.tcGetAttr(oldTermios.addr) != -1:
    rawTermios = oldTermios
    rawTermios.c_iflag = rawTermios.c_iflag and not Cflag(BRKINT or ICRNL or INPCK or ISTRIP or IXON)
    rawTermios.c_lflag = rawTermios.c_lflag and not Cflag(ECHO or ICANON or IEXTEN or ISIG)
    rawTermios.c_cc[VMIN] = 1.cuchar
    rawTermios.c_cc[VTIME] = 0.cuchar
    discard fd.tcSetAttr(TCSADRAIN, rawTermios.addr)
    drained = true

  while true:
    s.FD_ZERO; fd.FD_SET(s)
    if posix.select(1, s.addr, nil, nil, tv.addr) <= 0:
      break
    discard posix.read(fd, buf[0].addr, 256)

  if drained:
    discard fd.tcSetAttr(TCSADRAIN, oldTermios.addr)

proc prepareChildTerminal*() =
  drainStdin()

proc initTerminal*() =
  stdout.write("\n")
  stdout.flushFile()
  gNoise = Noise.init()
  gNoise.setCompletionHook(completeCallback)
  gNoise.historySetMaxLen(1000)
  noiseio.installShutdownHandler()
  resetTerminalModes()

proc readLineInput*(prompt: Styler): tuple[success: bool, line: string] =
  gNoise.setPrompt(prompt)
  if gNoise.readLine():
    result = (true, gNoise.getLine())
  else:
    result = (false, "")

proc historySaveToFile*(path: string) =
  discard gNoise.historySave(path)

proc historyLoadFromFile*(path: string) =
  discard gNoise.historyLoad(path)

proc isShuttingDown*(): bool =
  noiseio.gShuttingDown

proc emitCurrentDir*(dir: string) =
  var encoded = ""
  for c in dir:
    case c
    of 'a'..'z', 'A'..'Z', '0'..'9', '/', '-', '.', '_', '~': encoded.add(c)
    else: encoded.add("%" & toHex(ord(c), 2))
  stdout.write("\e]7;file://localhost" & encoded & "\e\\")
  stdout.flushFile()
