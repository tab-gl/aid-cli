//! `aid completions` — generate shell completion scripts to stdout.

use crate::error::{AidError, Result};

const USAGE: &str = "Usage: aid completions <bash|zsh|fish|powershell>";

pub fn run(argv: &[String]) -> Result<()> {
    if argv.len() == 1 && matches!(argv[0].as_str(), "--help" | "-h" | "help") {
        println!(
            "\
{USAGE}

SHELLS
  bash         GNU Bash completion script
  zsh          Zsh completion script (compdef)
  fish         Fish shell completion script
  powershell   PowerShell Register-ArgumentCompleter script"
        );
        return Ok(());
    }

    if argv.len() != 1 {
        return Err(AidError::new(USAGE));
    }

    let script = match argv[0].to_ascii_lowercase().as_str() {
        "bash" => BASH,
        "zsh" => ZSH,
        "fish" => FISH,
        "powershell" | "pwsh" => POWERSHELL,
        other => {
            return Err(AidError::new(format!(
                "Unsupported shell: {other}\n{USAGE}"
            )));
        }
    };
    print!("{script}");
    Ok(())
}

const BASH: &str = r#"_aid_completions() {
  local cur prev cmd sub
  cur="${COMP_WORDS[COMP_CWORD]}"
  prev="${COMP_WORDS[COMP_CWORD-1]}"
  cmd="${COMP_WORDS[1]:-}"
  sub="${COMP_WORDS[2]:-}"

  local commands="setup init login logout whoami test-auth doctor apps app clients link sync sdk config cache upgrade completions version help"
  if [[ ${COMP_CWORD} -eq 1 ]]; then
    COMPREPLY=( $(compgen -W "${commands} --help -h --version -v" -- "${cur}") )
    return 0
  fi

  case "${cmd}" in
    setup|init)
      COMPREPLY=( $(compgen -W "--interactive -i --wizard -w --name -n --redirect -r --scope -s --recover --force -f --help -h" -- "${cur}") )
      ;;
    login|logout)
      COMPREPLY=( $(compgen -W "--help -h" -- "${cur}") )
      ;;
    whoami|test-auth)
      COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") )
      ;;
    doctor)
      if [[ "${prev}" == "--check" ]]; then
        COMPREPLY=( $(compgen -W "environment installation auth network project sdk filesystem configuration updates" -- "${cur}") )
      else
        COMPREPLY=( $(compgen -W "--verbose -v --json --offline --fix --check --help -h" -- "${cur}") )
      fi
      ;;
    apps|app)
      if [[ ${COMP_CWORD} -eq 2 ]]; then
        COMPREPLY=( $(compgen -W "list create get update delete help --help -h" -- "${cur}") )
      else
        case "${sub}" in
          list) COMPREPLY=( $(compgen -W "--search --limit --json --help -h" -- "${cur}") ) ;;
          create|update) COMPREPLY=( $(compgen -W "--name -n --description -d --help -h" -- "${cur}") ) ;;
          get) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
          delete) COMPREPLY=( $(compgen -W "--help -h" -- "${cur}") ) ;;
        esac
      fi
      ;;
    clients)
      if [[ ${COMP_CWORD} -eq 2 ]]; then
        COMPREPLY=( $(compgen -W "list create get delete rotate-secret help --help -h" -- "${cur}") )
      else
        case "${sub}" in
          list) COMPREPLY=( $(compgen -W "--search --limit --json --help -h" -- "${cur}") ) ;;
          create) COMPREPLY=( $(compgen -W "--name -n --redirect -r --scope -s --id -i --public -p --help -h" -- "${cur}") ) ;;
          get) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
          delete|rotate-secret) COMPREPLY=( $(compgen -W "--help -h" -- "${cur}") ) ;;
        esac
      fi
      ;;
    link)
      COMPREPLY=( $(compgen -W "--client -c --force -f --help -h" -- "${cur}") )
      ;;
    sync)
      COMPREPLY=( $(compgen -W "--dry-run --json --help -h" -- "${cur}") )
      ;;
    sdk)
      if [[ ${COMP_CWORD} -eq 2 ]]; then
        COMPREPLY=( $(compgen -W "status install upgrade repair help --help -h" -- "${cur}") )
      else
        case "${sub}" in
          status) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
          install|upgrade) COMPREPLY=( $(compgen -W "--force -f --help -h" -- "${cur}") ) ;;
          repair) COMPREPLY=( $(compgen -W "--help -h" -- "${cur}") ) ;;
        esac
      fi
      ;;
    config)
      if [[ ${COMP_CWORD} -eq 2 ]]; then
        COMPREPLY=( $(compgen -W "show validate path help --help -h" -- "${cur}") )
      else
        COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") )
      fi
      ;;
    cache)
      if [[ ${COMP_CWORD} -eq 2 ]]; then
        COMPREPLY=( $(compgen -W "status clean help --help -h" -- "${cur}") )
      else
        case "${sub}" in
          status) COMPREPLY=( $(compgen -W "--json --help -h" -- "${cur}") ) ;;
          clean) COMPREPLY=( $(compgen -W "--update --all --json --help -h" -- "${cur}") ) ;;
        esac
      fi
      ;;
    upgrade)
      COMPREPLY=( $(compgen -W "--check --version --yes -y --offline --json --help -h" -- "${cur}") )
      ;;
    completions)
      COMPREPLY=( $(compgen -W "bash zsh fish powershell --help -h" -- "${cur}") )
      ;;
  esac
}
complete -F _aid_completions aid ace-id aidc
"#;

const ZSH: &str = r#"#compdef aid ace-id aidc

_aid() {
  local -a commands
  commands=(
    'setup:Set up a project and create remote resources'
    'init:Alias for setup'
    'login:Sign in via Ace ID'
    'logout:Sign out and delete local tokens'
    'whoami:Show the signed-in account'
    'test-auth:Verify the current session against the API'
    'doctor:Diagnose environment, auth, network, project, and SDK health'
    'apps:Manage applications'
    'app:Alias for apps'
    'clients:Manage OAuth clients'
    'link:Link an existing application to this folder'
    'sync:Preview or apply remote metadata changes'
    'sdk:Inspect or manage the project SDK'
    'config:Show, validate, or locate CLI configuration'
    'cache:Inspect or clean CLI caches'
    'upgrade:Check for or install a newer CLI release'
    'completions:Generate shell completion scripts'
    'version:Show CLI version'
    'help:Show help information'
  )

  _arguments -C \
    '(-h --help)'{-h,--help}'[Show help]' \
    '(-v --version)'{-v,--version}'[Show version]' \
    '1: :->cmd' \
    '*::arg:->args'

  case "$state" in
    cmd)
      _describe -t commands 'aid command' commands
      ;;
    args)
      case "$words[1]" in
        doctor)
          _arguments \
            '(-v --verbose)'{-v,--verbose}'[Include detailed evidence]' \
            '--json[Emit machine-readable JSON report]' \
            '--offline[Skip network-dependent checks]' \
            '--fix[Apply safe reversible repairs]' \
            '*--check[Limit checks to category]:category:(environment installation auth network project sdk filesystem configuration updates)'
          ;;
        sdk)
          _values 'sdk subcommand' 'status[Inspect SDK]' 'install[Install SDK]' 'upgrade[Upgrade SDK]' 'repair[Repair SDK]'
          ;;
        config)
          _values 'config subcommand' 'show[Show effective config]' 'validate[Validate config]' 'path[Show config paths]'
          ;;
        cache)
          _values 'cache subcommand' 'status[Show cache status]' 'clean[Clean cache files]'
          ;;
        apps|app)
          _values 'apps subcommand' 'list' 'create' 'get' 'update' 'delete'
          ;;
        clients)
          _values 'clients subcommand' 'list' 'create' 'get' 'delete' 'rotate-secret'
          ;;
        completions)
          _values 'shell' 'bash' 'zsh' 'fish' 'powershell'
          ;;
        upgrade)
          _arguments \
            '--check[Only check for updates]' \
            '--version[Target specific version]:version:' \
            '(-y --yes)'{-y,--yes}'[Skip confirmation prompts]' \
            '--offline[Do not make network requests]' \
            '--json[Emit JSON output]'
          ;;
        sync)
          _arguments '--dry-run[Preview without writing]' '--json[Emit JSON output]'
          ;;
      esac
      ;;
  esac
}

compdef _aid aid ace-id aidc
"#;

const FISH: &str = r#"for bin in aid ace-id aidc
  complete -c $bin -f
  complete -c $bin -n __fish_use_subcommand -a setup -d 'Set up a project'
  complete -c $bin -n __fish_use_subcommand -a init -d 'Alias for setup'
  complete -c $bin -n __fish_use_subcommand -a login -d 'Sign in via Ace ID'
  complete -c $bin -n __fish_use_subcommand -a logout -d 'Sign out'
  complete -c $bin -n __fish_use_subcommand -a whoami -d 'Show signed-in account'
  complete -c $bin -n __fish_use_subcommand -a test-auth -d 'Verify current session'
  complete -c $bin -n __fish_use_subcommand -a doctor -d 'Diagnose CLI and project health'
  complete -c $bin -n __fish_use_subcommand -a apps -d 'Manage applications'
  complete -c $bin -n __fish_use_subcommand -a app -d 'Alias for apps'
  complete -c $bin -n __fish_use_subcommand -a clients -d 'Manage OAuth clients'
  complete -c $bin -n __fish_use_subcommand -a link -d 'Link an application'
  complete -c $bin -n __fish_use_subcommand -a sync -d 'Sync .aid.json metadata'
  complete -c $bin -n __fish_use_subcommand -a sdk -d 'Inspect or manage the project SDK'
  complete -c $bin -n __fish_use_subcommand -a config -d 'Show or validate CLI configuration'
  complete -c $bin -n __fish_use_subcommand -a cache -d 'Inspect or clean CLI cache'
  complete -c $bin -n __fish_use_subcommand -a upgrade -d 'Upgrade the CLI'
  complete -c $bin -n __fish_use_subcommand -a completions -d 'Generate shell completions'
  complete -c $bin -n __fish_use_subcommand -a version -d 'Show CLI version'
  complete -c $bin -n __fish_use_subcommand -a help -d 'Show help'

  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l verbose -s v -d 'Verbose output'
  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l json -d 'JSON output'
  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l offline -d 'Offline mode'
  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l fix -d 'Apply safe repairs'
  complete -c $bin -n '__fish_seen_subcommand_from doctor' -l check -xa 'environment installation auth network project sdk filesystem configuration updates'

  complete -c $bin -n '__fish_seen_subcommand_from apps app' -a 'list create get update delete'
  complete -c $bin -n '__fish_seen_subcommand_from clients' -a 'list create get delete rotate-secret'
  complete -c $bin -n '__fish_seen_subcommand_from sdk' -a 'status install upgrade repair'
  complete -c $bin -n '__fish_seen_subcommand_from config' -a 'show validate path'
  complete -c $bin -n '__fish_seen_subcommand_from cache' -a 'status clean'
  complete -c $bin -n '__fish_seen_subcommand_from completions' -a 'bash zsh fish powershell'
  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l check -d 'Check only'
  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l version -d 'Target version'
  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l yes -s y -d 'Skip confirmation'
  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l offline -d 'Offline mode'
  complete -c $bin -n '__fish_seen_subcommand_from upgrade' -l json -d 'JSON output'
  complete -c $bin -n '__fish_seen_subcommand_from sync' -l dry-run -d 'Preview changes'
  complete -c $bin -n '__fish_seen_subcommand_from sync' -l json -d 'JSON output'
end
"#;

const POWERSHELL: &str = r#"$scriptBlock = {
  param($wordToComplete, $commandAst, $cursorPosition)
  $tokens = $commandAst.CommandElements | ForEach-Object { $_.Extent.Text }
  $top = @(
    'setup','init','login','logout','whoami','test-auth','doctor',
    'apps','app','clients','link','sync','sdk','config','cache',
    'upgrade','completions','version','help'
  )
  $subs = @{
    'apps'        = @('list','create','get','update','delete')
    'app'         = @('list','create','get','update','delete')
    'clients'     = @('list','create','get','delete','rotate-secret')
    'sdk'         = @('status','install','upgrade','repair')
    'config'      = @('show','validate','path')
    'cache'       = @('status','clean')
    'completions' = @('bash','zsh','fish','powershell')
    'doctor'      = @('--verbose','--json','--offline','--fix','--check')
    'upgrade'     = @('--check','--version','--yes','--offline','--json')
    'sync'        = @('--dry-run','--json')
  }

  $candidates = if ($tokens.Count -le 1 -or ($tokens.Count -eq 2 -and $wordToComplete)) {
    $top
  } elseif ($subs.ContainsKey($tokens[1])) {
    $subs[$tokens[1]]
  } else {
    @()
  }

  $candidates | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
    [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
  }
}
Register-ArgumentCompleter -Native -CommandName @('aid','ace-id','aidc') -ScriptBlock $scriptBlock
"#;
