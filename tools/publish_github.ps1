#!/usr/bin/env pwsh
<#
.SYNOPSIS
  把 QuizAce-iOS 工程发布到 GitHub，触发 build-ios 工作流，下载未签名 IPA。

.DESCRIPTION
  不需要本机安装 git：全程用 GitHub REST API 完成 建仓库 → 上传文件 → 触发工作流 → 轮询 → 下载 artifact。
  Token 需要 classic PAT 的 repo + workflow 权限（或 fine-grained：Administration/Contents/Actions 读写）。

.EXAMPLE
  pwsh tools/publish_github.ps1 -TokenFile "$HOME\.qza_github_token"

.EXAMPLE
  pwsh tools/publish_github.ps1 -Token "ghp_xxx" -Repo QuizAce-iOS -Private
#>
[CmdletBinding()]
param(
    [string]$Token = '',
    [string]$TokenFile = (Join-Path $HOME '.qza_github_token'),
    [string]$Repo = 'QuizAce-iOS',
    [string]$Owner = '',
    [switch]$Private,
    [string]$OutDir = '',
    [int]$TimeoutMinutes = 30,
    [string[]]$DeletePaths = @(),
    [switch]$ListOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Windows PowerShell 5.1 默认不启用 TLS 1.2，GitHub API 会直接握手失败
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

$ProjectDir = Split-Path -Parent $PSScriptRoot          # repo 根目录（tools 的上一级）
$WorkRoot = Split-Path -Parent $ProjectDir              # 输出目录默认放这里
$ApiBase = 'https://api.github.com'
$ArtifactName = 'QuizAce-unsigned-ipa'
$WorkflowFile = 'ios.yml'

if (-not $OutDir) { $OutDir = $WorkRoot }

# ---------------------------------------------------------------- 收集文件

# Windows PowerShell 5.1 没有 [IO.Path]::GetRelativePath，这里自己算
function Get-RelativePath {
    param([string]$Base, [string]$Full)
    $baseUri = New-Object System.Uri(($Base.TrimEnd('\') + '\'))
    $fullUri = New-Object System.Uri($Full)
    return ([System.Uri]::UnescapeDataString($baseUri.MakeRelativeUri($fullUri).ToString()) -replace '\\', '/')
}

$skipDirs = @('.git', 'build', 'build-ios', 'DerivedData', 'node_modules', 'Payload', '.github-tmp')
$files = @()
Get-ChildItem -Path $ProjectDir -Recurse -File -Force | ForEach-Object {
    $rel = Get-RelativePath -Base $ProjectDir -Full $_.FullName
    $top = ($rel -split '/')[0]
    if ($skipDirs -contains $top) { return }
    if ($rel -match '\.(ipa|xcodeproj)$') { return }
    if ($rel -like '.git/*' -or $rel -eq '.github_token') { return }
    $files += [pscustomobject]@{ Rel = $rel; Full = $_.FullName; Size = $_.Length }
}
$files = $files | Sort-Object Rel

if ($ListOnly) {
    "将上传 $($files.Count) 个文件："
    $files | ForEach-Object { '  {0} ({1} bytes)' -f $_.Rel, $_.Size }
    exit 0
}

# ---------------------------------------------------------------- Token

if (-not $Token -and (Test-Path -LiteralPath $TokenFile)) {
    $Token = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $TokenFile)) -replace "^\uFEFF", ''
    $Token = $Token.Trim()
}
if (-not $Token -and $env:GITHUB_TOKEN) { $Token = $env:GITHUB_TOKEN.Trim() }
if (-not $Token) {
    throw "缺少 GitHub token：用 -Token，或把 PAT 写到 $TokenFile（首尾空白会被忽略）"
}

$Headers = @{
    Authorization          = "Bearer $Token"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'QuizAce-release-script'
}

function Invoke-Api {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [object]$Body,
        [switch]$Allow404
    )
    $params = @{ Method = $Method; Uri = "$ApiBase$Path"; Headers = $Headers; ErrorAction = 'Stop' }
    if ($null -ne $Body) {
        $params['Body'] = ($Body | ConvertTo-Json -Depth 8 -Compress)
        $params['ContentType'] = 'application/json'
    }
    try {
        return Invoke-RestMethod @params
    } catch {
        $status = $null
        if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
        }
        if ($Allow404 -and $status -eq 404) { return $null }
        $detail = $_.ErrorDetails.Message
        if (-not $detail -and $_.Exception.Response) {
            try {
                $reader = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                $detail = $reader.ReadToEnd()
            } catch {}
        }
        if (-not $detail) { $detail = $_.Exception.Message }
        throw ("{0} {1} 失败: {2}" -f $Method, $Path, $detail)
    }
}

# ---------------------------------------------------------------- 建仓库

$me = Invoke-Api -Method GET -Path '/user'
if (-not $Owner) { $Owner = $me.login }
"账号: $($me.login)"

$repoInfo = Invoke-Api -Method GET -Path "/repos/$Owner/$Repo" -Allow404
if (-not $repoInfo) {
    "创建仓库 $Owner/$Repo ..."
    $repoInfo = Invoke-Api -Method POST -Path '/user/repos' -Body @{
        name        = $Repo
        private     = [bool]$Private
        auto_init   = $true
        description = '题库助手 iOS（WKWebView 注入版）'
    }
    Start-Sleep -Seconds 2
} else {
    "仓库已存在: $($repoInfo.html_url)"
}
$branch = $repoInfo.default_branch
if (-not $branch) { $branch = 'main' }
"仓库: $($repoInfo.html_url)  默认分支: $branch"

# ---------------------------------------------------------------- 一次提交上传全部文件

# 先记住当前最大 run id：push 触发的运行要按 id 大于它来找
$runsBefore = Invoke-Api -Method GET -Path "/repos/$Owner/$Repo/actions/runs?branch=$branch&per_page=10"
$maxIdBefore = 0
if ($runsBefore.total_count -gt 0) {
    $maxIdBefore = ($runsBefore.workflow_runs | Measure-Object -Property id -Maximum).Maximum
}

# 用 Git Data API 把 16 个文件合成一次 commit：只触发一次 push 工作流，也避免并发取消。
$ref = Invoke-Api -Method GET -Path "/repos/$Owner/$Repo/git/ref/heads/$branch"
$baseSha = $ref.object.sha
$baseCommit = Invoke-Api -Method GET -Path "/repos/$Owner/$Repo/git/commits/$baseSha"
$baseTree = $baseCommit.tree.sha

$treeEntries = @()
foreach ($f in $files) {
    $content = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($f.Full))
    $blob = Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/git/blobs" -Body @{ content = $content; encoding = 'base64' }
    $treeEntries += @{ path = $f.Rel; mode = '100644'; type = 'blob'; sha = $blob.sha }
    "  ↑ $($f.Rel) ($($f.Size) bytes)"
}
foreach ($del in $DeletePaths) {
    $treeEntries += @{ path = $del; mode = '100644'; type = 'blob'; sha = $null }
    "  ✗ 删除 $del"
}

$newTree = Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/git/trees" -Body @{ base_tree = $baseTree; tree = $treeEntries }
$newCommit = Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/git/commits" -Body @{
    message = "sync: QuizAce-iOS"
    tree    = $newTree.sha
    parents = @($baseSha)
}
Invoke-Api -Method PATCH -Path "/repos/$Owner/$Repo/git/refs/heads/$branch" -Body @{
    sha   = $newCommit.sha
    force = $true
} | Out-Null
"提交完成: $($newCommit.sha.Substring(0, 7))  共 $($files.Count) 个文件"

# ---------------------------------------------------------------- 触发工作流


"触发工作流 $WorkflowFile ..."

# push 事件通常会自动触发一次；等 60 秒，没有就 workflow_dispatch，避免白跑两次 macOS 构建
function Find-NewRun {
    param([string]$Ref, [long]$AfterId)
    $list = Invoke-Api -Method GET -Path "/repos/$Owner/$Repo/actions/runs?branch=$Ref&per_page=20"
    return ($list.workflow_runs | Where-Object { $_.id -gt $AfterId } | Sort-Object -Property id -Descending | Select-Object -First 1)
}

$run = $null
$pushDeadline = (Get-Date).AddSeconds(60)
while (-not $run -and (Get-Date) -lt $pushDeadline) {
    Start-Sleep -Seconds 8
    $run = Find-NewRun -Ref $branch -AfterId $maxIdBefore
}

if (-not $run) {
    "没有检测到 push 触发的运行，改用 workflow_dispatch ..."
    try {
        Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/actions/workflows/$WorkflowFile/dispatches" -Body @{ ref = $branch } | Out-Null
    } catch {
        throw "触发失败（token 需要 workflow 权限）：$($_.Exception.Message)"
    }
}

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while (-not $run) {
    if ((Get-Date) -gt $deadline) { throw "工作流没有启动（超时 $TimeoutMinutes 分钟），检查仓库 Actions 是否被禁用" }
    Start-Sleep -Seconds 10
    $run = Find-NewRun -Ref $branch -AfterId $maxIdBefore
}
"运行: $($run.html_url)"

while ($run.status -ne 'completed') {
    if ((Get-Date) -gt $deadline) { throw "等待工作流超时（$TimeoutMinutes 分钟）。运行页: $($run.html_url)" }
    "  状态: $($run.status)"
    Start-Sleep -Seconds 10
    $run = Invoke-Api -Method GET -Path "/repos/$Owner/$Repo/actions/runs/$($run.id)"
}

"工作流结束: $($run.conclusion)  $($run.html_url)"
if ($run.conclusion -ne 'success') {
    $logPath = Join-Path $WorkRoot 'QuizAce-actions-logs.zip'
    & curl.exe -sSL -H "Authorization: Bearer $Token" -o $logPath "$ApiBase/repos/$Owner/$Repo/actions/runs/$($run.id)/logs"
    "已保存日志: $logPath"
    throw "构建失败（$($run.conclusion)），先看 $($run.html_url) 或本机日志 zip"
}

# ---------------------------------------------------------------- 下载 artifact

$artifacts = Invoke-Api -Method GET -Path "/repos/$Owner/$Repo/actions/runs/$($run.id)/artifacts"
$artifact = $artifacts.artifacts | Where-Object { $_.name -eq $ArtifactName } | Select-Object -First 1
if (-not $artifact) {
    throw "没找到 artifact '$ArtifactName'，检查工作流上传步骤"
}

$downloadUrl = $artifact.archive_download_url
$artifactZip = Join-Path $OutDir 'QuizAce-unsigned-ipa.zip'
& curl.exe -sSL -H "Authorization: Bearer $Token" -o $artifactZip $downloadUrl
"artifact: $artifactZip ($((Get-Item $artifactZip).Length) bytes)"

$extractDir = Join-Path $OutDir 'QuizAce-ipa-extract'
if (Test-Path -LiteralPath $extractDir) { Remove-Item -LiteralPath $extractDir -Recurse -Force }
Expand-Archive -LiteralPath $artifactZip -DestinationPath $extractDir -Force
$ipa = Get-ChildItem -Path $extractDir -Recurse -Filter '*.ipa' | Select-Object -First 1
if (-not $ipa) { throw "artifact 里没有 .ipa" }

$finalIpa = Join-Path $OutDir 'QuizAce-unsigned.ipa'
Copy-Item -LiteralPath $ipa.FullName -Destination $finalIpa -Force
$hash = (Get-FileHash -LiteralPath $finalIpa -Algorithm SHA256).Hash
"IPA: $finalIpa ($((Get-Item $finalIpa).Length) bytes)"
"SHA256: $hash"
"运行页: $($run.html_url)"
