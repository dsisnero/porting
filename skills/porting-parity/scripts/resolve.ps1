# Prints the absolute path to a verified release binary.
$ErrorActionPreference = "Stop"
if (-not (Get-Command ruby -ErrorAction SilentlyContinue)) {
    Write-Error "porting resolver: Ruby 2.6 or later is required (https://www.ruby-lang.org)"
    exit 1
}
& ruby (Join-Path $PSScriptRoot "resolve.rb") @args
exit $LASTEXITCODE
