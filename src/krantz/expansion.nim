# A fast ZSH alternative written in Nim
#
# (c) 2026 George Lemon | GPL-v3 License
#          Made by Humans from OpenPeeps
#          https://github.com/georgelemon/krantz

import std/[algorithm, os, strutils, posix, tables]
import ./types
import ./parser

proc tildeExpand*(word: string): string =
  if word.len == 0 or word[0] != '~': return word
  try:
    result = os.expandTilde(word)
  except OSError:
    result = word

proc isSimpleVarRef(word: string): bool =
  if word.len < 2 or word[0] != '$': return false
  if word.contains('`') or word.contains("$("): return false
  var i = 1
  if word[i] == '{':
    inc i
    if i >= word.len: return false
    while i < word.len and word[i] != '}':
      inc i
    if i >= word.len: return false
    inc i
    result = i >= word.len
  else:
    if not (word[i] == '_' or word[i].isAlphaAscii): return false
    while i < word.len and (word[i] == '_' or word[i].isAlphaNumeric):
      inc i
    result = i >= word.len

proc expandSimpleVar(word: string; vars: TableRef[string, string]): string =
  # Special parameters resolved by krantz itself, never by the delegated
  # shell (whose $? and $$ would describe the `sh -c printf` child).
  if word == "$?" or word == "${?}":
    if vars != nil and vars.hasKey("?"): return vars["?"]
    return "0"
  if word == "$$" or word == "${$}":
    return $getpid()
  var varName: string
  var i = 1
  if word[i] == '{':
    inc i
    while i < word.len and word[i] != '}':
      varName.add(word[i]); inc i
  else:
    while i < word.len and (word[i] == '_' or word[i].isAlphaNumeric):
      varName.add(word[i]); inc i
  if vars != nil and vars.hasKey(varName):
    return vars[varName]
  return os.getEnv(varName)

proc executeAndCapture(cmd: string): string =
  var pipefds: array[2, cint]
  if posix.pipe(pipefds) != 0: return ""

  let pid = fork()
  if pid < 0:
    discard close(pipefds[0]); discard close(pipefds[1])
    return ""

  if pid == 0:
    discard close(pipefds[0])
    discard dup2(pipefds[1], 1)
    discard close(pipefds[1])
    discard execlp("/bin/sh".cstring, "sh".cstring, "-c".cstring, cmd.cstring, nil)
    quit(1)

  discard close(pipefds[1])
  var buf: array[4096, char]
  while true:
    let n = read(pipefds[0], buf[0].addr, 4096)
    if n <= 0: break
    for j in 0..<int(n):
      result.add(buf[j])
  discard close(pipefds[0])
  var status: cint = 0
  discard waitpid(pid, status, 0)

  while result.len > 0 and result[^1] == '\n':
    result.setLen(result.len - 1)

proc substituteSpecialVars(word: string,
    vars: TableRef[string, string]): string =
  ## Replaces $?/$$/${?}/${$} embedded in a larger word with krantz's own
  ## values. Without this the word delegates to /bin/sh, whose $? is the
  ## delegated child's (always 0 for the printf probe).
  proc specialValue(kind: char): string =
    if kind == '?':
      if vars != nil and vars.hasKey("?"): return vars["?"]
      return "0"
    result = $getpid()
  var i = 0
  while i < word.len:
    if word[i] == '$' and i + 1 < word.len:
      if word[i+1] in {'?', '$'}:
        result.add specialValue(word[i+1])
        i += 2
        continue
      if word[i+1] == '{' and i + 3 < word.len and
          word[i+2] in {'?', '$'} and word[i+3] == '}':
        result.add specialValue(word[i+2])
        i += 4
        continue
    result.add word[i]
    inc i

proc expandWordViaShell*(word: string; vars: TableRef[string, string]): string =
  var savedEnv: seq[(string, string)] = @[]
  if vars != nil:
    for k, v in vars.pairs:
      if k == "?": continue  # special parameter, not an env var
      savedEnv.add((k, os.getEnv(k)))
      os.putEnv(k, v)

  var quoted = "\""
  for c in word:
    case c
    of '\\', '"':
      quoted.add('\\'); quoted.add(c)
    else:
      quoted.add(c)
  quoted.add("\"")
  result = executeAndCapture("printf \"%s\" " & quoted)

  if vars != nil:
    for item in savedEnv:
      if item[1].len > 0: os.putEnv(item[0], item[1])
      else: os.delEnv(item[0])

proc globMatch(name: string, pattern: string): bool =
  var ni = 0; var pi = 0
  while ni < name.len and pi < pattern.len:
    case pattern[pi]
    of '*':
      inc pi
      if pi >= pattern.len: return true
      while ni < name.len:
        if globMatch(name[ni..^1], pattern[pi..^1]):
          return true
        inc ni
      return false
    of '?':
      inc ni; inc pi
    else:
      if pattern[pi] != name[ni]: return false
      inc ni; inc pi

  while pi < pattern.len and pattern[pi] == '*': inc pi
  return ni == name.len and pi == pattern.len

proc expandGlob*(word: string): seq[string] =
  if not word.contains({'*', '?', '['}):
    return @[word]

  let (dir, pattern) = if word.contains('/'):
    (word.parentDir(), word.extractFilename())
  else:
    (".", word)

  result = @[]
  let absDir = tildeExpand(dir)
  try:
    for kind, path in walkDir(absDir):
      let name = path.extractFilename()
      if globMatch(name, pattern):
        if dir == ".":
          result.add(name)
        else:
          result.add(dir / name)
  except OSError:
    discard

  if result.len == 0:
    result = @[word]
  elif result.len > 1:
    sort(result, cmp[string])

proc isValidVarName(s: string): bool =
  if s.len == 0: return false
  if s[0] != '_' and not s[0].isAlphaAscii: return false
  for i in 1..<s.len:
    if s[i] != '_' and not s[i].isAlphaNumeric:
      return false
  true

proc isAssignment(word: string; quoteKind: QuoteKind): bool =
  if quoteKind != qkNone: return false
  let eq = word.find('=')
  if eq <= 0: return false
  isValidVarName(word[0..eq-1])

proc expandWord*(word: string; quoteKind: QuoteKind; vars: TableRef[string, string]): seq[string] =
  var w = word
  if quoteKind != qkSingle:
    w = substituteSpecialVars(w, vars)

  if quoteKind == qkNone and w.len > 0 and w[0] == '~':
    w = tildeExpand(w)

  if quoteKind != qkSingle and (w.contains('$') or w.contains('`')):
    if isSimpleVarRef(w):
      w = expandSimpleVar(w, vars)
    else:
      w = expandWordViaShell(w, vars)

  if quoteKind == qkNone and (w.contains('*') or w.contains('?') or w.contains('[')):
    result = expandGlob(w)
  else:
    result = @[w]

proc expandRedirTarget(target: string; vars: TableRef[string, string]): string =
  var t = substituteSpecialVars(target, vars)
  if t.len > 0 and t[0] == '~':
    t = tildeExpand(t)
  if t.contains('$') or t.contains('`'):
    if isSimpleVarRef(t):
      t = expandSimpleVar(t, vars)
    else:
      t = expandWordViaShell(t, vars)
  result = t

proc expandLine*(parsed: ParsedLine; vars: TableRef[string, string]): ParsedLine =
  result = parsed
  for pipe in result.pipelines.mitems:
    for cmd in pipe.commands:
      cmd.envVars = @[]

      var newArgs: seq[string] = @[]
      var newQuotes: seq[QuoteKind] = @[]
      var assigns: seq[(string, string)] = @[]
      var seenCommand = false
      var i = 0
      while i < cmd.args.len:
        let arg = cmd.args[i]
        let qk = if i < cmd.argQuotes.len: cmd.argQuotes[i] else: qkNone
        # Assignments are only leading words before the command name
        # (`FOO=bar cmd`, or a line of pure assignments). A `NAME=value`
        # word after the command is an ordinary argument (`echo FOO=bar`).
        if not seenCommand and isAssignment(arg, qk):
          let eq = arg.find('=')
          let varName = arg[0..eq-1]
          var varValue = arg[eq+1..^1]
          if varValue.len == 0 and i + 1 < cmd.args.len and
             i + 1 < cmd.argQuotes.len and cmd.argQuotes[i+1] == qkDouble:
            varValue = cmd.args[i+1]
            inc i
          varValue = substituteSpecialVars(varValue, vars)
          if varValue.contains('~') or varValue.contains('$') or varValue.contains('`'):
            if isSimpleVarRef(varValue):
              varValue = expandSimpleVar(varValue, vars)
            else:
              varValue = expandWordViaShell(varValue, vars)
            if varValue.len > 0 and varValue[0] == '~':
              varValue = tildeExpand(varValue)
          assigns.add((varName, varValue))
        else:
          seenCommand = true
          let expanded = expandWord(arg, qk, vars)
          for e in expanded:
            newArgs.add(e)
            newQuotes.add(qk)
        inc i
      if newArgs.len == 0 and cmd.redirects.len == 0:
        # Pure assignment line: set shell variables persistently.
        for assign in assigns:
          if vars != nil: vars[assign[0]] = assign[1]
      else:
        cmd.envVars = assigns
      cmd.args = newArgs
      cmd.argQuotes = newQuotes

      for redir in cmd.redirects.mitems:
        if redir.target.len > 0:
          redir.target = expandRedirTarget(redir.target, vars)

# --------------------------------------------------------------------------- #
# alias expansion (text level, before parsing)
# --------------------------------------------------------------------------- #
#
# Aliases expand only in command position (start of a pipeline segment,
# after `|`, `;`, `&&`, `||`, `&`, or leading assignments), mirroring
# POSIX shells. Expansion works on lexer tokens and re-serializes the
# line, so an alias body may itself contain pipelines and operators.
# `active` guards against recursion (`alias a='a -l'`, cycles a->b->a).

proc expandAliasTokens(tokens: seq[Token], aliases: TableRef[string, string],
    active: seq[string]): seq[Token] =
  var expectCommand = true
  var redirTarget = false
  for tok in tokens:
    if tok.kind == tokEOF:
      continue
    if tok.kind == tokWord:
      if redirTarget:
        result.add tok
        redirTarget = false
        continue
      if expectCommand and tok.quoteKind == qkNone and
          aliases.hasKey(tok.value) and tok.value notin active:
        var bodyTokens: seq[Token] = @[]
        for t in lexLine(aliases[tok.value]):
          if t.kind != tokEOF:
            bodyTokens.add t
        let expandedBody = expandAliasTokens(bodyTokens, aliases,
          active & tok.value)
        for t in expandedBody:
          result.add t
        if expandedBody.len == 0:
          expectCommand = true
        else:
          case expandedBody[^1].kind
          of tokPipe, tokSemicolon, tokAnd, tokOr, tokBackground:
            expectCommand = true
          else:
            expectCommand = false
        continue
      result.add tok
      if expectCommand and isAssignment(tok.value, tok.quoteKind):
        expectCommand = true
      else:
        expectCommand = false
    else:
      result.add tok
      case tok.kind
      of tokRedirOut, tokRedirOutApp, tokRedirIn, tokBothOut, tokFdDup:
        redirTarget = true
      of tokPipe, tokSemicolon, tokAnd, tokOr, tokBackground:
        expectCommand = true
      else:
        discard

proc escapeBareWord(value: string): string =
  for c in value:
    if c in {' ', '\t', '\n', '|', ';', '&', '>', '<', '#', '\'', '"', '\\',
             '$', '`', '(', ')', '*', '?', '[', ']', '{', '}', '!'}:
      result.add '\\'
    result.add c

proc tokensToLine(tokens: seq[Token]): string =
  for tok in tokens:
    if result.len > 0 and not result.endsWith(' '):
      result.add ' '
    case tok.kind
    of tokWord:
      case tok.quoteKind
      of qkSingle:
        result.add "'" & tok.value & "'"
      of qkDouble:
        let esc = tok.value.replace("\\", "\\\\").replace("\"", "\\\"")
        result.add "\"" & esc & "\""
      else:
        result.add escapeBareWord(tok.value)
    of tokPipe:
      result.add '|'
    of tokSemicolon:
      result.add ';'
    of tokAnd:
      result.add "&&"
    of tokOr:
      result.add "||"
    of tokBackground:
      result.add '&'
    of tokRedirOut:
      result.add '>'
    of tokRedirOutApp:
      result.add ">>"
    of tokRedirIn:
      result.add '<'
    of tokBothOut:
      result.add "&>"
    of tokFdDup:
      result.add tok.value
    of tokEOF:
      discard

proc expandAliases*(line: string, aliases: TableRef[string, string]): string =
  ## Returns `line` with command-position aliases expanded (recursively,
  ## cycle-safe). With no aliases defined the line is returned unchanged.
  if aliases == nil or aliases.len == 0:
    return line
  var toks: seq[Token] = @[]
  for t in lexLine(line):
    if t.kind != tokEOF:
      toks.add t
  result = tokensToLine(expandAliasTokens(toks, aliases, @[]))
