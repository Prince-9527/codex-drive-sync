param([Parameter(Mandatory=$true)][string]$Config,[string]$SessionRoot,[string]$DataRoot,[string]$ImportFile,[string]$RemoteName,
      [switch]$ReportProjects, [switch]$PullOnly)
$Config=(Resolve-Path -LiteralPath $Config).Path
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Web.Extensions
$json=New-Object System.Web.Script.Serialization.JavaScriptSerializer
$json.MaxJsonLength=134217728
$utf=New-Object System.Text.UTF8Encoding($true)
if(!$SessionRoot){
 $base=if($env:CODEX_HOME){$env:CODEX_HOME}else{"$env:USERPROFILE\.codex"}
 $SessionRoot=Join-Path $base 'sessions'
}
if(!$DataRoot){$DataRoot=Join-Path $Config '交接记录'}
[void][IO.Directory]::CreateDirectory($DataRoot)
foreach($check in $Config,$DataRoot){
 if((Get-Item -LiteralPath $check).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Linked root'}
}
$fs=New-Object -ComObject Scripting.FileSystemObject
$vol=@{}
foreach($d in $fs.Drives){
 try{if($d.IsReady -and $d.DriveType -in 1,2){$vol[[string]$d.SerialNumber]=$d.Path}}catch{}
}
$projects=@();$keys=@()
foreach($line in [IO.File]::ReadAllLines((Join-Path $Config 'projects.txt'))){
 $key,$serial,$rel=$line.Split('|')
 if(!$vol.ContainsKey($serial)){throw "找不到移动分区 $serial，请确认硬盘分区均已挂载。"}
 if($key -in $keys){throw 'Duplicate project key'}
 $keys+=@($key)
 if($key -notmatch '^\d{2}$' -or $rel -notmatch '^\\[^\\]' -or $rel -match '[:|]|\\\.\.(\\|$)'){throw 'Invalid project'}
 $path=$vol[$serial]+$rel
 if(!(Test-Path -LiteralPath $path -PathType Container)){throw "找不到项目 $path"}
 $dir=Join-Path $DataRoot ($key+'-'+[IO.Path]::GetFileName($path))
 [void][IO.Directory]::CreateDirectory($dir)
 if ((Get-Item -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked handoff directory' }
 $projects+= [pscustomobject]@{Path=$path;Dir=$dir}
 if ($ReportProjects) {
  $details = [ordered]@{key=$key; path=$path; dir=$dir}
  Write-Output ('CDS-PROJECT ' + (ConvertTo-Json -InputObject $details -Compress))
 }
}
function Save-Text($file,$body){
 if([IO.File]::Exists($file) -and [IO.File]::ReadAllText($file) -ceq $body){return}
 $tmp=$file+'.'+[guid]::NewGuid().ToString()+'.tmp'
 [IO.File]::WriteAllText($tmp,$body,$utf)
 if([IO.File]::Exists($file)){[IO.File]::Replace($tmp,$file,$file+'.bak')}else{[IO.File]::Move($tmp,$file)}
}
function Export-Chat($file){
 $r=[IO.StreamReader]::new([IO.File]::Open($file,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite),[Text.Encoding]::UTF8)
 try{
  $first=$r.ReadLine()
  if(!$first){return}
  $meta=$json.DeserializeObject($first).payload
  if($meta.source -isnot [string] -or $meta.parent_thread_id){return}
  $wd=([string]$meta.cwd -replace '^\\\\\?\\','').TrimEnd('\')
  $p=$projects | Where-Object {$_.Path -eq $wd} | Select-Object -First 1
  if(!$p){return}
  $id=([guid]$meta.id).ToString()
  $dest=Join-Path $p.Dir "$id.md"
  $b=New-Object Text.StringBuilder
  $last='';$ask='';$answer='';$done=$false
  $handoffTurn=$false
  while($null -ne ($line=$r.ReadLine())){
   $head=$line.Substring(0,[Math]::Min(500,$line.Length))
   if ($head -match '"type"\s*:\s*"event_msg".*?"type"\s*:\s*"task_started"') {
    $handoffTurn=$false
    continue
   }
   if ($head -notmatch '"type"\s*:\s*"response_item".*?"type"\s*:\s*"(message|function_call_output)"'){continue}
   # Desktop delegation prompts can be function results instead of user messages.
   if ($Matches[1] -eq 'function_call_output' -and $head -notmatch '"(create_thread|send_message_to_thread)"') {continue}
   $a=$json.DeserializeObject($line)
   $m=$a.payload
   if ($m.type -eq 'function_call_output') {
    if ($m.namespace -eq 'codex_app' -and $m.name -in 'create_thread','send_message_to_thread' -and
        $m.output -match '(?s)^\s*<codex_delegation>.*?<input>\s*(\[codex-drive-sync:sidebar:v1\]|为「[^\r\n]+」建立一条从 Google Drive 交接副本接续工作的聊天。)') {
     $handoffTurn=$true
    }
    continue
   }
   if($m.type -ne 'message' -or $m.role -notin 'user','assistant'){continue}
   if ($handoffTurn -and $m.role -eq 'assistant') {continue}
   $parts=foreach($item in $m.content){
    if($item.type -eq 'input_image'){'[图片未导出，请查阅原始附件]';continue}
    if($item.type -notin 'input_text','output_text','text'){continue}
    $s=([string]$item.text).Trim()
    if(!$s -or $s -match '^(# AGENTS\.md instructions|<(environment_context|skill|permissions instructions|turn_aborted|subagent_notification|app-context|image|/image|user_instructions|collaboration_mode|system-reminder)\b)'){continue}
    if($s -match '^<send_user_message_question_reply>'){
     $reply=$json.DeserializeObject(($s -replace '</?send_user_message_question_reply>','').Trim())
     foreach($pair in $reply){"$($pair.question) → $($pair.answer)"}
    }else{$s}
   }
   $msg=($parts -join "`r`n").Trim()
   if(!$msg){continue}
   if ($m.role -eq 'user') {
    $handoffTurn = $msg -match '^(\[codex-drive-sync:sidebar:v1\]|为「[^\r\n]+」建立一条从 Google Drive 交接副本接续工作的聊天。)'
    if ($handoffTurn) {continue}
   }
   $last=([datetimeoffset]::Parse($a.timestamp)).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
   if($m.role -eq 'user'){$role='用户';$ask=$msg;$answer='';$done=$false}
   elseif($m.phase -eq 'commentary'){$role='进度';if(!$done){$answer=$msg}}
   else{$role='助手';$answer=$msg;$done=$true}
   [void]$b.AppendLine("## $last $role").AppendLine().AppendLine($msg).AppendLine()
  }
  if(!$last -or !$ask){return}
  $body=$b.ToString()
  if([IO.File]::Exists($dest) -and [IO.File]::Exists("$dest.status") -and (Canon $body) -ceq (Canon ([IO.File]::ReadAllText($dest)))){return}
  if([IO.File]::Exists($dest) -and !$body.StartsWith([IO.File]::ReadAllText($dest),[StringComparison]::Ordinal)){
   $prior=[IO.File]::ReadAllText($dest)
   $oldTime=[regex]::Matches($prior,'(?m)^## (\S+) (用户|助手|进度)\r?$') | Select-Object -Last 1
   if(!$oldTime){throw 'Malformed local history'}
   $stamp=$oldTime.Groups[1].Value
   if($last -lt $stamp){return}
   if($last -eq $stamp){throw 'Conflicting equal timestamps'}
  }
  Save-Text $dest $body
  $status=if($done){'有最终回复，实际完成度以正文及文件为准'}else{'未见最终回复，请核对未完成工作'}
  Save-Text "$dest.status" "$last`r`n记录文件 $id.md`r`n原工作目录 $wd`r`n$status`r`n`r`n### 最近用户消息`r`n$ask`r`n`r`n### 最近回复或进度`r`n$answer"
  $script:count++
 }finally{$r.Dispose()}
}

function Digest([string]$body){
 $sha=[Security.Cryptography.SHA256]::Create()
 try{return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($body))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
}
function Canon([string]$body){return ($body.Replace([string][char]13,'').TrimEnd()+[char]10)}
$stage=Join-Path $DataRoot 'drive-outbox'
[void][IO.Directory]::CreateDirectory($stage)
if((Get-Item -LiteralPath $stage).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Linked outbox'}
$split="`n=== CODEX CHAT V1 ===`n"
if($ImportFile){
 if($RemoteName -cnotmatch '^cds1-(\d\d)-([a-f0-9-]{36})-(\d{17})-([a-f0-9]{64})\.txt$'){throw 'Invalid name'}
 $key=$Matches[1];$id=([guid]$Matches[2]).ToString();$hash=$Matches[4]
 $p=@($projects | Where-Object {[IO.Path]::GetFileName($_.Dir).StartsWith($key+'-')})
 if($p.Count -ne 1){throw 'Unknown project'}
 $raw=Canon ([IO.File]::ReadAllText((Resolve-Path -LiteralPath $ImportFile).Path))
 if((Digest $raw) -cne $hash){throw 'Checksum mismatch'}
 $chunks=$raw.Split([string[]]@($split),2,[StringSplitOptions]::None)
 if($chunks.Length -ne 2 -or !$chunks[0].Contains("记录文件 $id.md") -or !$chunks[1].StartsWith('## ')){throw 'Invalid snapshot'}
 $file=Join-Path $p[0].Dir "$id.md"
 $old=if(Test-Path -LiteralPath $file){(Canon ([IO.File]::ReadAllText($file))).TrimEnd()}else{''}
 $incoming=$chunks[0].Substring(0,24)
 if(($incoming -replace '\D','') -ne $RemoteName.Split('-')[-2]){throw 'Bad time'}
 $lastTime=if(Test-Path -LiteralPath "$file.status"){[IO.File]::ReadAllText("$file.status").Substring(0,24)}else{''}
 if($incoming -gt $lastTime){
  $crlf=[string][char]13+[char]10
  Save-Text $file (($chunks[1].Replace([string][char]10,$crlf))+$crlf)
  Save-Text "$file.status" ($chunks[0].Replace([string][char]10,$crlf))
 }elseif($incoming -eq $lastTime -and $old -cne $chunks[1].TrimEnd()){throw "Conflict $id"}
}
$count=0;$errorsFound=0
if($PullOnly){
 Write-Host '仅拉取云端更新。'
}elseif(Test-Path -LiteralPath $SessionRoot){
 foreach($file in Get-ChildItem -LiteralPath $SessionRoot -Filter '*.jsonl' -File -Recurse){
  try{Export-Chat $file.FullName}catch{$errorsFound++;Write-Warning "$($file.Name) $($_.Exception.GetType().Name) 行 $($_.InvocationInfo.ScriptLineNumber) 导出异常，原记录保留。"}
 }
}else{Write-Warning '本机尚未找到 Codex 会话目录，只读取已有交接记录。'}
Write-Host "本机更新 $count 个主对话。硬盘中已有的其他对话会保留。"
$i=0
foreach($p in $projects){
 $all=@(Get-ChildItem -LiteralPath $p.Dir -Filter '*.md.status' -File | ForEach-Object {[IO.File]::ReadAllText($_.FullName)} | Sort-Object -Descending)
 $i++
 Write-Host "[$i] $($p.Path)  硬盘对话数 $($all.Count)"
 if($all.Count){Save-Text (Join-Path $p.Dir '最近进度.md') ("# 交接记录（UTC 时间，新到旧，历史内容仅作参考）`r`n`r`n"+($all -join "`r`n`r`n---`r`n`r`n"))}
}
function Encode-Text([string]$s){[Net.WebUtility]::HtmlEncode($s)}
$nav=New-Object Text.StringBuilder
$main=New-Object Text.StringBuilder
$idx=0
foreach($p in $projects){
 $name=Encode-Text ([IO.Path]::GetFileName($p.Path))
 [void]$nav.Append("<h3>$name</h3>")
 $records=Get-ChildItem -LiteralPath $p.Dir -Filter '*.md.status' -File | Sort-Object {[IO.File]::ReadAllText($_.FullName)} -Descending
 foreach($record in $records){
  $idx++
  $md=$record.FullName.Substring(0,$record.FullName.Length-7)
  $raw=[IO.File]::ReadAllText($md).Replace([string][char]13,'')
  $date=[IO.File]::ReadAllText($record.FullName).Substring(0,16).Replace('T',' ')
  $title=([regex]::Match($raw,'(?ms)^## [^\r\n]+ 用户\s+(.{1,38})').Groups[1].Value -replace '\s+',' ')
  $title=Encode-Text $title
  [void]$nav.Append("<a href='#t$idx'><small>$date UTC</small><br>$title</a>")
  [void]$main.Append("<article id='t$idx'><h2>$name</h2><small>最后更新 $date UTC · 对话 $idx</small>")
  foreach($block in [regex]::Split($raw,'(?m)(?=^## \d{4}-\d\d-\d\dT[\d:.]+Z (?:用户|助手|进度)\r?$)')){
   if($block -match '(?s)^## (\S+) (用户|助手|进度)\s+(.*)$'
){
    $time=$Matches[1].Substring(0,19).Replace('T',' ')
    $role=$Matches[2];$content=Encode-Text ($Matches[3].Trim())
    [void]$main.Append("<section class='$role'><b>$role</b> <small>$time UTC</small><pre>$content</pre></section>")
   }
  }
  [void]$main.Append("</article>")
 }
}
$page=@"
<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'"><title>项目聊天记录</title>
<style>*{box-sizing:border-box}body{margin:0;background:#f4f6f8;color:#1b3041;font:16px/1.7 'Microsoft YaHei',sans-serif}nav{position:fixed;width:295px;height:100vh;overflow:auto;background:#132c3c;color:white;padding:24px}a{display:block;color:#ddf3f6;text-decoration:none;padding:10px;border-radius:8px;font-size:14px;overflow-wrap:anywhere}a:hover{background:#245369}small{opacity:.78;font-size:12px}main{margin-left:295px;padding:12px 5%;max-width:1250px}article{padding:22px 0;border-bottom:2px solid #9baebd}article:target h2{color:#007668}section{margin:18px 0;padding:17px 22px;background:white;border-radius:12px}.用户{background:#d9efe9;margin-left:7%}.进度{border-left:3px solid #b7c8d5;color:#425968;background:transparent;font-size:14px;padding:6px 14px}pre{white-space:pre-wrap;overflow-wrap:anywhere;font:inherit;margin:6px 0}h2,h3{margin-bottom:4px}@media(max-width:760px){nav{position:static;width:auto;height:auto}main{margin:0}}</style>
<nav><h2>项目聊天记录</h2><small>共 $idx 个对话 · Ctrl + F 搜索全文<br>离线副本 · 图片附件未包含</small>$nav</nav><main>$main</main></html>
"@
Save-Text (Join-Path $DataRoot '打开聊天记录.html') $page
if($errorsFound){throw "$errorsFound 个文件读取异常，请等任务结束后重试。"}

foreach($p in $projects){
 $key=[IO.Path]::GetFileName($p.Dir).Substring(0,2)
 foreach($status in Get-ChildItem -LiteralPath $p.Dir -File -Filter '*.md.status'){
  if($status.Name -notmatch '^([a-f0-9-]{36})\.md\.status$'){continue}
  $id=([guid]$Matches[1]).ToString()
  $file=Join-Path $p.Dir "$id.md"
  if(($status.Attributes -bor (Get-Item -LiteralPath $file).Attributes) -band [IO.FileAttributes]::ReparsePoint){throw 'Linked file'}
  $info=([IO.File]::ReadAllText($status.FullName)).TrimEnd()
  $ts=$info.Substring(0,24) -replace '\D',''
  if($ts.Length -ne 17 -or !$info.Contains("记录文件 $id.md")){throw 'Invalid status'}
  $raw=Canon ($info+$split+[IO.File]::ReadAllText($file))
  if($raw -match '-----BEGIN [A-Z ]*PRIVATE KEY-----|sk-[a-zA-Z0-9_-]{28,}|ghp_[a-zA-Z0-9]{30,}|AIza[A-Za-z0-9_-]{35}|github_pat_[A-Za-z0-9_]{40,}'){throw "Review possible credential $id"}
  $name="cds1-$key-$id-$ts-$(Digest $raw).txt"
  $to=Join-Path $stage $name
  if(!(Test-Path -LiteralPath $to)){[IO.File]::WriteAllText($to,$raw,[Text.UTF8Encoding]::new($false))}
  if((Get-FileHash -LiteralPath $to).Hash -ne (Digest $raw)){throw 'Damaged outbox'}
  Write-Output $to
 }
}
