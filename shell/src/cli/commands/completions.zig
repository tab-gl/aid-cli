//! cli/commands/completions.zig — emit lightweight shell completion scripts.
//! Byte-identical port of rust/crates/aid-cli/src/cli/commands/completions.rs;
//! script bodies extracted verbatim from that file (do not edit by hand).

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");

const alloc = main_mod.a;

const USAGE = "Usage: aid completions <bash|zsh|fish|powershell>";

pub fn run(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 0) {
        return errmod.failMsg(USAGE);
    }
    const shell = argv[0];
    if (std.mem.eql(u8, shell, "--help") or std.mem.eql(u8, shell, "-h") or std.mem.eql(u8, shell, "help")) {
        term.println(USAGE);
        return;
    }
    if (argv.len > 1) {
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ argv[1], USAGE }) catch USAGE);
    }

    var buf: [64]u8 = undefined;
    if (shell.len < buf.len) {
        const lowered = std.ascii.lowerString(&buf, shell);
        if (std.mem.eql(u8, lowered, "bash")) {
            term.writeOutRaw(BASH ++ "\n");
            return;
        }
        if (std.mem.eql(u8, lowered, "zsh")) {
            term.writeOutRaw(ZSH ++ "\n");
            return;
        }
        if (std.mem.eql(u8, lowered, "fish")) {
            term.writeOutRaw(FISH ++ "\n");
            return;
        }
        if (std.mem.eql(u8, lowered, "powershell") or std.mem.eql(u8, lowered, "pwsh")) {
            term.writeOutRaw(POWERSHELL ++ "\n");
            return;
        }
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unsupported shell `{s}`. Expected bash, zsh, fish, or powershell.", .{shell}) catch "Unsupported shell.");
    }
    return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unsupported shell `{s}`. Expected bash, zsh, fish, or powershell.", .{shell}) catch "Unsupported shell.");
}

const BASH =
    \\_aid_completions() {
    \\  local cur prev cmd sub
    \\  cur="${COMP_WORDS[COMP_CWORD]}"
    \\  prev="${COMP_WORDS[COMP_CWORD-1]}"
    \\  cmd="${COMP_WORDS[1]}"
    \\  sub="${COMP_WORDS[2]}"
    \\
    \\  local globals="--quiet -q --verbose --no-interactive --ascii --screen-reader --profile --help -h --version -v"
    \\  local commands="setup init login logout whoami test-auth doctor network project apps app clients link sync sdk config cache upgrade migrate completions menu search examples suggest version help"
    \\
    \\  if [[ "${prev}" == "--profile" ]]; then
    \\    COMPREPLY=( $(compgen -W "$(aid suggest config profile use "${cur}" 2>/dev/null)" -- "${cur}") )
    \\    return 0
    \\  fi
    \\
    \\  if [[ ${COMP_CWORD} -eq 1 ]]; then
    \\    COMPREPLY=( $(compgen -W "${commands} ${globals}" -- "${cur}") )
    \\    return 0
    \\  fi
    \\
    \\  case "${cmd}" in
    \\    setup|init)
    \\      COMPREPLY=( $(compgen -W "--interactive -i --name -n --redirect -r --scope -s --force -f --recover --help -h" -- "${cur}") )
    \\      ;;
    \\    whoami|test-auth)
    \\      COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") )
    \\      ;;
    \\    doctor)
    \\      if [[ "${prev}" == "--check" ]]; then
    \\        COMPREPLY=( $(compgen -W "environment installation auth network project sdk filesystem configuration updates" -- "${cur}") )
    \\      else
    \\        COMPREPLY=( $(compgen -W "--verbose --json --fix --dry-run --yes -y --report --offline --check --help -h" -- "${cur}") )
    \\      fi
    \\      ;;
    \\    network)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "diagnose help --help -h" -- "${cur}") )
    \\      else
    \\        COMPREPLY=( $(compgen -W "--host --timeout --json --help -h" -- "${cur}") )
    \\      fi
    \\      ;;
    \\    project)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "list current switch add remove prune help --help -h" -- "${cur}") )
    \\      elif [[ "${sub}" == "switch" || "${sub}" == "remove" ]]; then
    \\        COMPREPLY=( $(compgen -W "$(aid suggest project "${sub}" "${cur}" 2>/dev/null) --print-path --force --json --help -h" -- "${cur}") )
    \\      else
    \\        COMPREPLY=( $(compgen -W "--name -n --dry-run --json --help -h" -- "${cur}") )
    \\      fi
    \\      ;;
    \\    apps|app)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "list create get update delete help --help -h" -- "${cur}") )
    \\      else
    \\        case "${sub}" in
    \\          list) COMPREPLY=( $(compgen -W "--search --limit --json --help -h" -- "${cur}") ) ;;
    \\          create|update) COMPREPLY=( $(compgen -W "--name -n --description -d --help -h" -- "${cur}") ) ;;
    \\          get) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
    \\          delete) COMPREPLY=( $(compgen -W "--help -h" -- "${cur}") ) ;;
    \\        esac
    \\      fi
    \\      ;;
    \\    clients)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "list create get delete rotate-secret help --help -h" -- "${cur}") )
    \\      else
    \\        case "${sub}" in
    \\          list) COMPREPLY=( $(compgen -W "--search --limit --json --help -h" -- "${cur}") ) ;;
    \\          create) COMPREPLY=( $(compgen -W "--name -n --redirect -r --scope -s --id -i --public -p --help -h" -- "${cur}") ) ;;
    \\          get) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
    \\          delete|rotate-secret) COMPREPLY=( $(compgen -W "--help -h" -- "${cur}") ) ;;
    \\        esac
    \\      fi
    \\      ;;
    \\    link)
    \\      COMPREPLY=( $(compgen -W "--client -c --force -f --help -h" -- "${cur}") )
    \\      ;;
    \\    sync)
    \\      COMPREPLY=( $(compgen -W "--dry-run --json --help -h" -- "${cur}") )
    \\      ;;
    \\    sdk)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "status install pin unpin upgrade update repair help --help -h" -- "${cur}") )
    \\      else
    \\        case "${sub}" in
    \\          status|pin|unpin) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
    \\          install|upgrade|update) COMPREPLY=( $(compgen -W "--force -f --help -h" -- "${cur}") ) ;;
    \\          repair) COMPREPLY=( $(compgen -W "--help -h" -- "${cur}") ) ;;
    \\        esac
    \\      fi
    \\      ;;
    \\    config)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "show validate path profile help --help -h" -- "${cur}") )
    \\      elif [[ "${sub}" == "profile" && ${COMP_CWORD} -eq 3 ]]; then
    \\        COMPREPLY=( $(compgen -W "list create use delete current show help --help -h" -- "${cur}") )
    \\      else
    \\        COMPREPLY=( $(compgen -W "--issuer --client-id --port --scopes --use --purge-tokens --json --help -h" -- "${cur}") )
    \\      fi
    \\      ;;
    \\    cache)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "status clean help --help -h" -- "${cur}") )
    \\      else
    \\        case "${sub}" in
    \\          status) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
    \\          clean) COMPREPLY=( $(compgen -W "--update --all --dry-run --json --help -h" -- "${cur}") ) ;;
    \\        esac
    \\      fi
    \\      ;;
    \\    migrate)
    \\      if [[ ${COMP_CWORD} -eq 2 ]]; then
    \\        COMPREPLY=( $(compgen -W "status apply --dry-run --yes -y --json --help -h" -- "${cur}") )
    \\      else
    \\        COMPREPLY=( $(compgen -W "--dry-run --yes -y --json --help -h" -- "${cur}") )
    \\      fi
    \\      ;;
    \\    upgrade)
    \\      if [[ "${prev}" == "--channel" ]]; then
    \\        COMPREPLY=( $(compgen -W "stable next" -- "${cur}") )
    \\      else
    \\        COMPREPLY=( $(compgen -W "--check --channel --version --rollback --yes -y --offline --json --help -h" -- "${cur}") )
    \\      fi
    \\      ;;
    \\    completions)
    \\      COMPREPLY=( $(compgen -W "bash zsh fish powershell --help -h" -- "${cur}") )
    \\      ;;
    \\    search|examples|suggest)
    \\      COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") )
    \\      ;;
    \\  esac
    \\}
    \\complete -F _aid_completions aid ace-id aidc

;

const ZSH =
    \\#compdef aid ace-id aidc
    \\
    \\_aid() {
    \\  local -a commands
    \\  commands=(
    \\    'setup:Set up a project and create remote resources'
    \\    'init:Alias for setup'
    \\    'login:Sign in via Ace ID'
    \\    'logout:Sign out and delete local tokens'
    \\    'whoami:Show the signed-in account'
    \\    'test-auth:Verify the current session against the API'
    \\    'doctor:Diagnose environment, auth, network, project, and SDK health'
    \\    'network:Diagnose DNS, proxy, TLS, and API reachability'
    \\    'project:List, inspect, switch, or prune registered projects'
    \\    'apps:Manage applications'
    \\    'app:Alias for apps'
    \\    'clients:Manage OAuth clients'
    \\    'link:Link an existing application to this folder'
    \\    'sync:Preview or apply remote metadata changes'
    \\    'sdk:Inspect, install, pin, unpin, upgrade, or repair the project SDK'
    \\    'config:Show, validate, locate CLI config, and manage profiles'
    \\    'cache:Inspect or clean CLI caches'
    \\    'upgrade:Check for, install, or roll back a CLI release'
    \\    'migrate:Inspect and migrate legacy ace-id-cli / ace-id-sdk state'
    \\    'completions:Generate shell completion scripts'
    \\    'menu:Open the categorized command menu'
    \\    'search:Search commands and workflow examples'
    \\    'examples:Show copy-ready workflow examples'
    \\    'suggest:Print context-aware command suggestions'
    \\    'version:Show CLI version'
    \\    'help:Show help information'
    \\  )
    \\
    \\  _arguments -C \
    \\    '(-q --quiet)'{-q,--quiet}'[Suppress informational output]' \
    \\    '--verbose[Show detailed output]' \
    \\    '--no-interactive[Disable interactive prompts]' \
    \\    '--ascii[Use ASCII-only symbols]' \
    \\    '--screen-reader[Use screen-reader-friendly plain output]' \
    \\    '--profile[Use a named configuration profile]:profile:' \
    \\    '(-h --help)'{-h,--help}'[Show help]' \
    \\    '(-v --version)'{-v,--version}'[Show version]' \
    \\    '1: :->cmd' \
    \\    '*::arg:->args'
    \\
    \\  case "$state" in
    \\    cmd)
    \\      _describe -t commands 'aid command' commands
    \\      ;;
    \\    args)
    \\      case "$words[1]" in
    \\        doctor)
    \\          _arguments \
    \\            '--verbose[Include detailed evidence]' \
    \\            '--json[Emit machine-readable JSON report]' \
    \\            '--offline[Skip network-dependent checks]' \
    \\            '--fix[Apply safe reversible repairs]' \
    \\            '--dry-run[Preview planned repairs without modifying files]' \
    \\            '(-y --yes)'{-y,--yes}'[Skip repair confirmation prompt]' \
    \\            '--report[Print secret-safe Markdown diagnostic report]' \
    \\            '*--check[Limit checks to category]:category:(environment installation auth network project sdk filesystem configuration updates)'
    \\          ;;
    \\        network)
    \\          _values 'network subcommand' 'diagnose[Run network diagnostics]'
    \\          ;;
    \\        project)
    \\          _values 'project subcommand' 'list' 'current' 'switch' 'add' 'remove' 'prune'
    \\          ;;
    \\        sdk)
    \\          _values 'sdk subcommand' 'status' 'install' 'pin' 'unpin' 'upgrade' 'update' 'repair'
    \\          ;;
    \\        config)
    \\          _values 'config subcommand' 'show' 'validate' 'path' 'profile'
    \\          ;;
    \\        cache)
    \\          _values 'cache subcommand' 'status' 'clean'
    \\          ;;
    \\        migrate)
    \\          _values 'migrate subcommand' 'status' 'apply'
    \\          ;;
    \\        apps|app)
    \\          _values 'apps subcommand' 'list' 'create' 'get' 'update' 'delete'
    \\          ;;
    \\        clients)
    \\          _values 'clients subcommand' 'list' 'create' 'get' 'delete' 'rotate-secret'
    \\          ;;
    \\        completions)
    \\          _values 'shell' 'bash' 'zsh' 'fish' 'powershell'
    \\          ;;
    \\        upgrade)
    \\          _arguments \
    \\            '--check[Only check for updates]' \
    \\            '--channel[Update channel]:channel:(stable next)' \
    \\            '--version[Target specific version]:version:' \
    \\            '--rollback[Restore newest standalone backup binary]' \
    \\            '(-y --yes)'{-y,--yes}'[Skip confirmation prompts]' \
    \\            '--offline[Do not make network requests]' \
    \\            '--json[Emit JSON output]'
    \\          ;;
    \\        sync)
    \\          _arguments '--dry-run[Preview without writing]' '--json[Emit JSON output]'
    \\          ;;
    \\      esac
    \\      ;;
    \\  esac
    \\}
    \\
    \\compdef _aid aid ace-id aidc

;

const FISH =
    \\for bin in aid ace-id aidc
    \\  complete -c $bin -f
    \\  complete -c $bin -l quiet -s q -d 'Suppress informational output'
    \\  complete -c $bin -l verbose -d 'Show detailed output'
    \\  complete -c $bin -l no-interactive -d 'Disable interactive prompts'
    \\  complete -c $bin -l ascii -d 'Use ASCII-only symbols'
    \\  complete -c $bin -l screen-reader -d 'Use screen-reader-friendly output'
    \\  complete -c $bin -l profile -r -d 'Named configuration profile'
    \\
    \\  complete -c $bin -n __fish_use_subcommand -a setup -d 'Set up a project'
    \\  complete -c $bin -n __fish_use_subcommand -a init -d 'Alias for setup'
    \\  complete -c $bin -n __fish_use_subcommand -a login -d 'Sign in via Ace ID'
    \\  complete -c $bin -n __fish_use_subcommand -a logout -d 'Sign out'
    \\  complete -c $bin -n __fish_use_subcommand -a whoami -d 'Show signed-in account'
    \\  complete -c $bin -n __fish_use_subcommand -a test-auth -d 'Verify current session'
    \\  complete -c $bin -n __fish_use_subcommand -a doctor -d 'Diagnose CLI and project health'
    \\  complete -c $bin -n __fish_use_subcommand -a network -d 'Diagnose DNS, proxy, and TLS'
    \\  complete -c $bin -n __fish_use_subcommand -a project -d 'Manage registered projects'
    \\  complete -c $bin -n __fish_use_subcommand -a apps -d 'Manage applications'
    \\  complete -c $bin -n __fish_use_subcommand -a app -d 'Alias for apps'
    \\  complete -c $bin -n __fish_use_subcommand -a clients -d 'Manage OAuth clients'
    \\  complete -c $bin -n __fish_use_subcommand -a link -d 'Link an application'
    \\  complete -c $bin -n __fish_use_subcommand -a sync -d 'Sync .aid.json metadata'
    \\  complete -c $bin -n __fish_use_subcommand -a sdk -d 'Inspect or manage the project SDK'
    \\  complete -c $bin -n __fish_use_subcommand -a config -d 'Manage CLI configuration and profiles'
    \\  complete -c $bin -n __fish_use_subcommand -a cache -d 'Inspect or clean CLI cache'
    \\  complete -c $bin -n __fish_use_subcommand -a upgrade -d 'Upgrade or roll back the CLI'
    \\  complete -c $bin -n __fish_use_subcommand -a migrate -d 'Migrate legacy ace-id-cli state'
    \\  complete -c $bin -n __fish_use_subcommand -a completions -d 'Generate shell completions'
    \\  complete -c $bin -n __fish_use_subcommand -a menu -d 'Open interactive command menu'
    \\  complete -c $bin -n __fish_use_subcommand -a search -d 'Search commands and examples'
    \\  complete -c $bin -n __fish_use_subcommand -a examples -d 'Show workflow examples'
    \\  complete -c $bin -n __fish_use_subcommand -a suggest -d 'Context-aware suggestions'
    \\  complete -c $bin -n __fish_use_subcommand -a version -d 'Show CLI version'
    \\  complete -c $bin -n __fish_use_subcommand -a help -d 'Show help'
    \\
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l verbose -d 'Verbose output'
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l json -d 'JSON output'
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l offline -d 'Offline mode'
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l fix -d 'Apply safe repairs'
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l dry-run -d 'Preview repairs'
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l yes -s y -d 'Skip confirmation'
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l report -d 'Markdown report'
    \\  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l check -xa 'environment installation auth network project sdk filesystem configuration updates'
    \\
    \\  complete -c $bin -n '__fish_seen_subcommand_from network' -a 'diagnose'
    \\  complete -c $bin -n '__fish_seen_subcommand_from project' -a 'list current switch add remove prune'
    \\  complete -c $bin -n '__fish_seen_subcommand_from apps app' -a 'list create get update delete'
    \\  complete -c $bin -n '__fish_seen_subcommand_from clients' -a 'list create get delete rotate-secret'
    \\  complete -c $bin -n '__fish_seen_subcommand_from sdk' -a 'status install pin unpin upgrade update repair'
    \\  complete -c $bin -n '__fish_seen_subcommand_from config' -a 'show validate path profile'
    \\  complete -c $bin -n '__fish_seen_subcommand_from cache' -a 'status clean'
    \\  complete -c $bin -n '__fish_seen_subcommand_from migrate' -a 'status apply'
    \\  complete -c $bin -n '__fish_seen_subcommand_from completions' -a 'bash zsh fish powershell'
    \\  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l check -d 'Check only'
    \\  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l channel -xa 'stable next' -d 'Update channel'
    \\  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l version -d 'Target version'
    \\  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l rollback -d 'Restore previous backup'
    \\  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l yes -s y -d 'Skip confirmation'
    \\  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l offline -d 'Offline mode'
    \\  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l json -d 'JSON output'
    \\end

;

const POWERSHELL =
    \\$scriptBlock = {
    \\  param($wordToComplete, $commandAst, $cursorPosition)
    \\  $tokens = $commandAst.CommandElements | ForEach-Object { $_.Extent.Text }
    \\  $top = @(
    \\    'setup','init','login','logout','whoami','test-auth','doctor','network',
    \\    'project','apps','app','clients','link','sync','sdk','config','cache',
    \\    'upgrade','migrate','completions','menu','search','examples','suggest',
    \\    'version','help'
    \\  )
    \\  $subs = @{
    \\    'network'     = @('diagnose')
    \\    'project'     = @('list','current','switch','add','remove','prune')
    \\    'apps'        = @('list','create','get','update','delete')
    \\    'app'         = @('list','create','get','update','delete')
    \\    'clients'     = @('list','create','get','delete','rotate-secret')
    \\    'sdk'         = @('status','install','pin','unpin','upgrade','update','repair')
    \\    'config'      = @('show','validate','path','profile')
    \\    'cache'       = @('status','clean')
    \\    'migrate'     = @('status','apply')
    \\    'completions' = @('bash','zsh','fish','powershell')
    \\    'doctor'      = @('--verbose','--json','--offline','--fix','--dry-run','--yes','--report','--check')
    \\    'upgrade'     = @('--check','--channel','--version','--rollback','--yes','--offline','--json')
    \\    'sync'        = @('--dry-run','--json')
    \\  }
    \\
    \\  $candidates = if ($tokens.Count -le 1 -or ($tokens.Count -eq 2 -and $wordToComplete)) {
    \\    $top
    \\  } elseif ($subs.ContainsKey($tokens[1])) {
    \\    $subs[$tokens[1]]
    \\  } else {
    \\    @()
    \\  }
    \\
    \\  $candidates | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
    \\    [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
    \\  }
    \\}
    \\Register-ArgumentCompleter -Native -CommandName @('aid','ace-id','aidc') -ScriptBlock $scriptBlock

;

test "completions scripts end with a newline" {
    try std.testing.expect(BASH.len > 100 and BASH[BASH.len - 1] == '\n');
    try std.testing.expect(ZSH[ZSH.len - 1] == '\n');
    try std.testing.expect(FISH[FISH.len - 1] == '\n');
    try std.testing.expect(POWERSHELL[POWERSHELL.len - 1] == '\n');
}
