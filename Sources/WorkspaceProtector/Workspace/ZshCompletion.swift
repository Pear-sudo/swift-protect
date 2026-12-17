extension ProtectorCommand {
    static let zshCompletion = #"""
    #compdef swift-protect
    _swift_protect() {
      local -a commands project mapping review
      commands=('protect:build a protected release' 'inspect:show the build plan' 'audit:check a distribution'
                'decode-log:restore protected logs' 'import-mapping:convert an encrypted mapping' 'completions:print completions')
      if (( CURRENT == 2 )); then
        _describe 'command' commands
        return
      fi
      local command=$words[2]
      shift words
      (( CURRENT-- ))
      project=('--configuration[build configuration]:configuration:(Release Debug)'
               '--scheme[protect a specific scheme and its dependencies]:scheme:'
               '(--destination)--platform[platform]:platform:(iOS macOS watchOS tvOS visionOS)'
               '(--platform)--destination[Xcode destination]:destination:'
               '--source-root[common source root]:root:_files -/' '--package-cache[Xcode packages]:packages:_files -/'
               '--config[protection policy]:JSON:_files -g "*.json"')
      mapping=('(--mapping)--release[release directory]:directory:_files -/' '(--release)--mapping[release mapping]:file:_files -g "*.json"')
      review=('--baseline[earlier report]:JSON:_files -g "*.json"' '--reviews[review file]:JSON:_files -g "*.json"' '--require-review[block pending reviews]')
      local -a opts
      opts=('(-h --help)'{-h,--help}'[show help]')
      case $command in
        protect|inspect)
          opts+=("${project[@]}" '1:workspace or project:_files -g "*.(xcworkspace|xcodeproj)"')
          if [[ $command = protect ]]; then
            opts+=("${review[@]}" '--no-sign[disable signing for the protected build]'
                   '(-o --output --release-dir)'{-o,--output}'[output parent]:parent:_files -/'
                   '(-o --output)--release-dir[exact release directory]:directory:_files -/' '(-f --force)'{-f,--force}'[replace verified release]')
          fi ;;
        audit)
          opts+=("${mapping[@]}" "${review[@]}" '1:distribution:_files -g "*.(app|xcarchive|ipa)"'
                 '--config[policy]:JSON:_files -g "*.json"' '(-o --output)'{-o,--output}'[new report]:file:_files') ;;
        decode-log) opts+=("${mapping[@]}" '1:log:_files') ;;
        import-mapping) opts+=('1:old mapping:_files -g "*.aesgcm"' '--key-file[legacy key]:key:_files' '(-o --output)'{-o,--output}'[new mapping]:file:_files') ;;
        completions) opts+=('1:shell:(zsh)') ;;
      esac
      _arguments -s -S "${opts[@]}"
    }
    compdef _swift_protect swift-protect
    """#
}
