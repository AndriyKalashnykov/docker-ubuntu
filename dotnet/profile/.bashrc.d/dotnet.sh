# dotnet image drop-in (dotnet/profile; sourced by the shared ~/.bashrc in
# interactive shells only). Tab completion for the dotnet CLI.
if command -v dotnet >/dev/null 2>&1; then
    # shellcheck disable=SC1090
    source <(dotnet completions script bash 2>/dev/null)
fi
