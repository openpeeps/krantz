<p align="center">
  Krantz ~ a fast ZSH alternative written in Nim<br>
  Compiled &bullet; YAML Command Policy &bullet; History
</p>

<p align="center">
  <code>nimble install krantz</code>
</p>

<p align="center">
  <a href="https://openpeeps.github.io/krantz">API reference</a><br>
  <img src="https://github.com/openpeeps/krantz/workflows/test/badge.svg" alt="Github Actions">  <img src="https://github.com/openpeeps/krantz/workflows/docs/badge.svg" alt="Github Actions">
</p>

> [!NOTE]
> Krantz is still a work in progress, but already pretty usable as a daily driver

## 😍 Key Features

- Interactive REPL with line editing and tab completion
- Git-aware completion: subcommands, branches/tags for checkout/switch/merge, remotes for push/pull
- Local executables run by bare name (no `./` needed; `PATH` lookup still wins)
- POSIX-style expansion: tilde, env vars, command substitution, glob (via delegated shell)
- Variable assignment (`FOO=bar`) with `export` / `unset`, `$?` exit-code variable
- Pipelines, redirections, conditional operators, and job control (`jobs`, `fg`, `bg`, `wait` for `&` pipelines)
- Policy engine to deny dangerous commands (matched by basename, through `sudo`/`command`/`env` prefixes)
- Persistent storage for history
- Styled configurable prompt (user, host, git, cwd)
- OSC 7 terminal cwd tracking
- YAML configuration (`~/.krantz/config.yaml`), startup lines in `~/.krantzrc`
- Scripting via `krantz -c <command>` or `krantz <script>`, with exit-code propagation
- Aliases (`alias` / `unalias`, command-position expansion)
- Builtins: `cd`, `pushd`, `popd`, `dirs`, `exit`, `logout`, `history`, `trash`, `export`, `unset`, `alias`, `unalias`, `type`, `which`, `command`, `help`, `clear`, `:`, `jobs`, `fg`, `bg`, `wait`

## Install
You need nim. Once built add it to your `/etc/shells`, then in Terminal app add the absolute path

## Examples

Run without arguments to enter the REPL shell:

```console
$ krantz -h
Usage: krantz [command]

Commands:
  config               Show current configuration
  config init          Create default config file
  config show          Show current configuration
  config deny list     List denied commands
  config deny add      <cmd>  Add command to deny list
  config deny remove   <cmd>  Remove command from deny list
  complete <word...>   Generate shell completions (e.g. complete "git checkout ")
  llm <provider>       Store an LLM provider (address, key, model)
  llm list             List configured LLM providers
  llm use <provider>   Set the default LLM provider
  help                 Show this help
  -c <command>         Run command and exit
  <script>             Run script file and exit
```

### Krantz Config

Configuration lives at `~/.krantz/config.yaml`. First-time initialization automatically creates the config file under `~/.krantz/` with a default policy that denies dangerous commands:

```yaml
policy:
  deny:
    - rm

history:
  maxSize: 1000

prompt:
  user: false       # show username in the cmd line
  host: false       # show hostname in the cmd line
  git: true         # enable git branch status
  cwdShort: false
```

Startup lines (aliases, variables, `cd`, ...) can also live in `~/.krantzrc`, which krantz executes in-process before the first prompt. The deny policy matches commands by basename, so `rm`, `./rm`, and `/bin/rm` are all denied, including through `sudo`/`command`/`env` prefixes. One known gap: command substitution is delegated to `/bin/sh` during expansion, before the policy check, so a denied command inside `$(...)` is not caught.

## Line Editing

Emacs keybindings, history search (Ctrl-R), kill/yank ring, incremental search, three-phase file path completion (case-insensitive on macOS).
```
[3/3]'git clone '> git clone git@github.com:openpeeps/zaiku.git
```

Executables in the current directory complete and run by bare name, no `./` prefix needed (`somebin<TAB>`, then `somebin args`). `PATH` is still searched first, so a same-named binary on `PATH` wins.

Git completion cycles candidates with TAB like file completion (shortest first, fuzzy fallback):

```
git che<TAB>          -> checkout (also cherry-pick)
git checkout <TAB>    -> cycles local/remote branches and tags
git switch fe<TAB>    -> feature
git checkout --d<TAB> -> --detach
```

The same logic is available from the CLI: `krantz complete "git checkout fe"` prints `feature`.

## Expansion

Tilde (`~`, `~user`) expansion is handled natively. All `$`-based expansion (environment variables, `${:-=+?}` operators, command substitution, arithmetic) and backtick substitution is delegated to `/bin/sh` via fork/exec, ensuring full shell compatibility. Globbing (`*`, `?`, `[...]`) is handled natively. Expansion order follows POSIX semantics.

## Terminal Integration

OSC 7 cwd emission for same-directory new tabs. Graceful SIGHUP/SIGTERM shutdown. SA_RESTART for SIGWINCH. Unknown CSI sequences consumed. Terminal modes reset at startup.

Child processes receive proper process-group membership (`setpgid`) and terminal foreground ownership (`tcsetpgrp`) via blocked `SIGTTOU`/`SIGTTIN`, matching the POSIX job-control model. After a foreground child exits, the terminal is reclaimed and input-affecting modes (mouse tracking, focus events, bracketed paste) are reset without disturbing the child's visible output. Stale stdin is drained before each child runs.

## Pipes & Redirection

Here's what krantz actually does for pipes and redirection, straight from the parser (`parser.nim`) and executor (`executor.nim`):

### Pipes

- True OS pipes: each `|` becomes a `posix.pipe()` + `fork()` + `dup2()`, so `cmd1 | cmd2 | cmd3` works across any number of commands, each command's stdout feeding the next one's stdin (`executor.nim:72-103`).
- Each pipeline runs as its own process group (`setpgid`, `tcsetpgrp`, blocked `SIGTTOU`/`SIGTTIN`) — proper POSIX job-control semantics, not just a chain of subprocesses (`executor.nim:163-177`).
- Combined with the separators: `&&`, `||`, `;`, and trailing `&` (background) — handled in `executeParsedLine` (`executor.nim:210-218`).

### Redirection

The parser tokenizes these forms (`parser.nim:56-90,146-214`), the executor applies them in the child via `dup2`/`open` (`executor.nim:109-138`):

```console
cmd > file       # stdout → file (truncate)
cmd >> file      # stdout → file (append)
cmd < file       # stdin  ← file
cmd 2> file      # numbered fd → file (stderr)
cmd 2>&1         # fd duplication (stderr → stdout)
cmd 1>&-         # close a file descriptor
cmd &> file      # stdout and stderr → same file
```

Redirections compose with pipes (a `2>` inside a pipeline applies to that command).

### What's not supported

- Here-documents (`<<EOF`) — the tokenizer only handles `<` and `<&`; `<<` isn't a token, so it won't work
- `<>` read-write, and process substitution (`<(…)`)

### 🗺 Roadmap

Ideas and planned features to evolve krantz into a full-featured ZSH/bash alternative:

- **Job control** ~ `fg`, `bg`, `jobs`, `wait` done; `Ctrl-Z` suspend/resume still missing
- **Completion system** ~ git completions done (subcommands, branches/tags, remotes, flags); generic per-command completers (npm packages, SSH hosts, Makefile targets), programmable completion akin to `zsh-completions` still missing
- **Syntax highlighting** ~ real-time highlighting of the input line
- **Autosuggestions** ~ grayed-out history-based suggestions as you type (fish/zsh-autosuggestions style)
- **Vim mode** ~ vi keybindings with visual/insert/normal modes
- **Directory jumper** ~ fuzzy directory navigation via `z`/`zoxide`-style frecency
- **Plugin system** ~ load external modules without recompiling the shell
- **Prompt themes** ~ user-switchable prompt presets with colors, segments, and status indicators
- **Alias expansion hints** ~ global and suffix aliases (basic command-position aliases done)
- **Keybinding config** ~ user-definable keybindings via YAML
- **History substring search** ~ type part of a command, press up-arrow to match (like `history-substring-search`)
- **Fuzzy matching** ~ integrate `fzf` for `Ctrl-T` file search, `Ctrl-R` history reverse search
- **Built-in help topics** ~ `help <topic>` for builtins, config, and keybindings (basic `help` done)
- **Session persistence** ~ save/restore REPL state (cwd, variables, history position)
- **LLM integration** ~ inline AI suggestions, natural-language-to-command translation
- **Config hot-reload** ~ apply config changes without restarting the shell
- **Mouse support** ~ click-to-position cursor in the REPL input line
- **Shell scripting** ~ `.krantzrc`, `krantz -c`, and script files done; shell functions and arrays still missing

### ❤ Contributions & Support
- 🐛 Found a bug? [Create a new Issue](https://github.com/openpeeps/krantz/issues)
- 👋 Wanna help? [Fork it!](https://github.com/openpeeps/krantz/fork)

### 🎩 License
GPLv3 license. [Made by Humans from OpenPeeps](https://github.com/openpeeps).<br>
Copyright OpenPeeps & Contributors &mdash; All rights reserved.
