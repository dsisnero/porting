# Prints the absolute path to a verified release binary.
$ErrorActionPreference = "Stop"
$script = Join-Path $PSScriptRoot "resolve.py"
if (Get-Command py -ErrorAction SilentlyContinue) {
    & py -3 $script
} elseif (Get-Command python3 -ErrorAction SilentlyContinue) {
    & python3 $script
} else {
    & python $script
}
exit $LASTEXITCODE
