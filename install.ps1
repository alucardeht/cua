[CmdletBinding()]
param(
    [string]$WriteConfig = ""
)

$ErrorActionPreference = 'Stop'

$McpScript = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "windows\cua_windows_mcp.py")).Path

$PythonCmd = Get-Command python -ErrorAction SilentlyContinue
if (-not $PythonCmd) {
    throw "Python was not found on PATH. Install Python 3.10+ first."
}

& python -c "import PIL" 2>$null
if ($LASTEXITCODE -ne 0) {
    throw "Pillow is required. Install with: python -m pip install --user Pillow"
}

& python $McpScript --version
& python $McpScript --self-check

if ($WriteConfig) {
    $CfgPath = [System.IO.Path]::GetFullPath($WriteConfig)
    $CfgDir = Split-Path -Parent $CfgPath
    if ($CfgDir) {
        New-Item -ItemType Directory -Force -Path $CfgDir | Out-Null
    }

    $Data = @{}
    if (Test-Path -LiteralPath $CfgPath) {
        $Raw = Get-Content -LiteralPath $CfgPath -Raw -Encoding UTF8
        if ($Raw -and $Raw.Trim()) {
            $Parsed = $Raw | ConvertFrom-Json
            foreach ($Prop in $Parsed.PSObject.Properties) {
                $Data[$Prop.Name] = $Prop.Value
            }
        }
    }

    $Servers = @{}
    if ($Data.ContainsKey("mcpServers") -and $null -ne $Data["mcpServers"]) {
        foreach ($Prop in $Data["mcpServers"].PSObject.Properties) {
            $Servers[$Prop.Name] = $Prop.Value
        }
    }
    $Servers["cua"] = @{
        command = "python"
        args    = @($McpScript, "--mcp")
    }
    $Data["mcpServers"] = $Servers

    $JsonText = ($Data | ConvertTo-Json -Depth 6) + "`n"
    [System.IO.File]::WriteAllText($CfgPath, $JsonText, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "Registered mcpServers.cua in $CfgPath"
} else {
    $Escaped = $McpScript -replace '\\', '\\'
    Write-Host "`nAdd this entry to your MCP client configuration:"
    Write-Host "{`n  `"mcpServers`": {`n    `"cua`": {`n      `"command`": `"python`",`n      `"args`": [`"$Escaped`", `"--mcp`"]`n    }`n  }`n}"
}
