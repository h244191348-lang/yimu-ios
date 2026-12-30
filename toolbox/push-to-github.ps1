$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

function Say($msg, $color = 'Gray') { Write-Host $msg -ForegroundColor $color }
function Line() { Write-Host '' }

Line
Say '=== 译幕 iOS App -> GitHub（云端编译） ===' 'Cyan'
Say "目录: $root"
Line

# ---------- 1. git 在不在 ----------
if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Say '[x] 没装 Git。下载地址: https://git-scm.com/download/win' 'Red'
    exit 1
}
Say '[1/5] git: ' 'Cyan'
git --version

# ---------- 2. git 身份（只存本仓库） ----------
$name = git config --local user.name
$email = git config --local user.email
if ([string]::IsNullOrWhiteSpace($name)) {
    Say '[2/5] 这个仓库还没配身份，问一次（只写进本仓库，不动你的全局设置）' 'Cyan'
    $n = Read-Host '    名字（GitHub 上显示用，随便填）'
    $e = Read-Host '    邮箱（GitHub 上显示用，随便填）'
    if ([string]::IsNullOrWhiteSpace($n)) { Say '    名字不能为空'; exit 1 }
    git config --local user.name $n
    git config --local user.email $e
    Say '    已记住。' 'Green'
} else {
    Say "[2/5] 身份: $name <$email>"
}

# ---------- 3. 初始化 + 提交 ----------
if (-not (Test-Path '.git')) {
    git init -b main 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        git init 2>&1 | Out-Null
        git symbolic-ref HEAD refs/heads/main
    }
    Say '[3/5] 已建 git 仓库（分支 main）'
} else {
    Say '[3/5] 仓库已存在'
}

git add -A
git commit -m '译幕 iOS App 源码 + 云编译流水线' 2>&1 | Select-Object -Last 2

# ---------- 4. 远程仓库地址 ----------
$remote = git remote get-url origin 2>$null
if ([string]::IsNullOrWhiteSpace($remote)) {
    Line
    Say '[4/5] 需要一个 GitHub 仓库地址' 'Yellow'
    Say ''
    Say '  如果还没建：打开 https://github.com/new' 'Gray'
    Say '    - Repository name: yimu-ios（随便起）' 'Gray'
    Say '    - 选 Public（公开仓库的 macOS 云机器免费）' 'Gray'
    Say '    - 不要勾 README / .gitignore / license' 'Gray'
    Say '    - 建好后页面上会给你一个地址，形如' 'Gray'
    Say '      https://github.com/你的ID/yimu-ios.git' 'Gray'
    Say ''
    $url = Read-Host '  粘贴仓库地址（直接回车跳过）'
    if ([string]::IsNullOrWhiteSpace($url)) {
        Line
        Say '本地仓库已经准备好了。建好 GitHub 仓库后，在命令行执行：' 'Cyan'
        Say '  cd "' + $root + '"' 'Cyan'
        Say '  git remote add origin <你的仓库地址>' 'Cyan'
        Say '  git push -u origin main' 'Cyan'
        exit 0
    }
    git remote add origin $url
    $remote = $url
    Say "    已关联: $remote" 'Green'
} else {
    Say "[4/5] 远程: $remote"
}

# ---------- 5. 推送 ----------
Line
Say '[5/5] 推送中...' 'Cyan'
git push -u origin main 2>&1 | ForEach-Object { Write-Host "    $_" }

if ($LASTEXITCODE -ne 0) {
    Line
    Say '推送失败。最常见是还没授权 GitHub。两种解法：' 'Red'
    Say ''
    Say '  A) 用 Personal Access Token（推荐）' 'Cyan'
    Say '     1. 打开 https://github.com/settings/tokens/new' 'Gray'
    Say '     2. Note 随便填，Expiration 选 90 天' 'Gray'
    Say '     3. 勾选 repo 这一项' 'Gray'
    Say '     4. 生成后复制那串 token（只显示一次）' 'Gray'
    Say '     5. 重新运行本脚本，推送时 Username 填你的 GitHub ID，' 'Gray'
    Say '        Password 粘贴 token' 'Gray'
    Say ''
    Say '  B) 装 GitHub CLI 后用浏览器登录' 'Cyan'
    Say '     winget install GitHub.cli' 'Gray'
    Say '     gh auth login' 'Gray'
    Say '     然后重跑本脚本' 'Gray'
    exit 1
}

$repoPath = ($remote -replace '^https://github\.com/', '' -replace '\.git$', '')
Line
Say '=== 推送成功 ===' 'Green'
Line
Say '接下来：' 'Cyan'
Say '  1) 打开这个仓库的 Actions 页：' 'Gray'
Say '     https://github.com/' + $repoPath + '/actions' 'Cyan'
Say '  2) 左边选「构建未签名 ipa」，等它跑完（3-8 分钟）' 'Gray'
Say '  3) 跑完后，页面底部 Artifacts 区域下载 Yimu-unsigned-ipa' 'Gray'
Say '  4) 解压得到 Yimu-unsigned.ipa，用你现有的侧载工具' 'Gray'
Say '     （iPASide / Sideloadly）拿免费 Apple ID 签名，装进 iPhone' 'Gray'
Say '     签名 7 天过期，一周重签一次' 'Gray'
Line
