// Codex functions.exec adapter. Pass only trusted local paths and a private folder ID.
async ({script,config,folder,pin,restoreTest=false,allowDiskWrite=false})=>{
 const assert=(yes,why)=>{if(!yes)throw Error(why)}
 assert(/^[\w-]{12,120}$/.test(folder)&&/^[a-f0-9]{64}$/i.test(pin),'Invalid binding')
 const q=x=>{assert(/^[a-z]:\\[^'\r\n‘’“”]+$/i.test(x),'Unsafe path');return "'"+x+"'"}
 const drive=async(action,args)=>{
   const r=await tools['mcp__codex_apps__google_drive_'+action](args)
   assert(!r.isError&&r.structuredContent,action+' failed')
   return r.structuredContent
 }
 const meta=fileId=>drive('get_file_metadata',{fileId,fields:'id,name,parents,mimeType,shared,sha256Checksum,size,webViewLink,trashed'})
 const folderInfo=await meta(folder)
 assert(folderInfo.shared===false&&folderInfo.file_or_folder==='folder','Private folder required')
 const run=async(cmd,disk=false)=>{
   let r=await tools.exec_command({cmd,...(disk&&allowDiskWrite?{sandbox_permissions:'require_escalated',justification:'允许更新已绑定移动盘上的聊天副本、进度及离线阅读页吗？'}:{}),max_output_tokens:20000})
   let out=r.output
   while(r.session_id){r=await tools.write_stdin({session_id:r.session_id,chars:''});out+=r.output}
   assert(r.exit_code===0,'Local sync failed. Check access, project mapping, session format or conflicting timestamps.')
   return out.trim()
 }
 const pre="$ErrorActionPreference='Stop';$cfg="+q(config)+";if((Get-FileHash -LiteralPath (Join-Path $cfg 'projects.txt')).Hash -ne '"+pin+"'){throw 'Binding changed'};"
 const staging=restoreTest?" -DataRoot (Join-Path $pwd 'work\\restore') -SessionRoot (Join-Path $pwd 'work\\missing-test-sessions')":""
 const cmd=pre+"& \"$env:SystemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoProfile -File "+q(script)+" -Config $cfg"+staging
 const pattern=/^cds1-(\d\d-[a-f0-9-]{36})-(\d{17})-([a-f0-9]{64})\.txt$/
 async function scan(extra=''){
   let data=await run(cmd+extra+";exit $LASTEXITCODE",!restoreTest)
   let map=new Map()
   for(let path of data.split(/\r?\n/)){
     let name=path.split('\\').pop(),m=pattern.exec(name)
     if(!m)continue
     let root=restoreTest?'\\work\\restore':config+'\\交接记录'
     assert(path.toLowerCase().endsWith((root+'\\drive-outbox\\'+name).toLowerCase()),'Outbox mismatch')
     map.set(m[1],{name,path,time:m[2],hash:m[3]})
   }
   return map
 }
 let local=await scan(), remote=new Map(), page_token, pages=0
 do{
   assert(++pages<=100,'Too many pages')
   let page=await drive('search',{special_filter_query_str:"'"+folder+"' in parents and trashed = false",topn:100,page_token})
   for(let f of page.results){
     let m=pattern.exec(f.title);if(!m)continue
     let old=remote.get(m[1])
     assert(!old||old.time!==m[2]||old.name===f.title,'Conflicting remote timestamps')
     if(!old||m[2]>old.time)remote.set(m[1],{id:f.id,name:f.title,time:m[2],hash:m[3]})
   }
   page_token=page.next_page_token
 }while(page_token)
 const verify=async f=>{
   let m=await meta(f.id)
   assert(m.shared===false&&m.parent_ids?.includes(folder)&&m.mime_type==='text/plain'&&m.title===f.name&&m.sha256_checksum===f.hash,'Drive verification failed')
   return m
 }
 let pulled=0,pushed=0,unchanged=0
 for(let [key,r] of remote){
   let l=local.get(key)
   if(l?.name===r.name){await verify(r);unchanged++;continue}
   if(l&&l.time>r.time)continue
   assert(!l||l.time!==r.time,'Conflicting timestamps')
   let m=await verify(r)
   let body=(await drive('fetch',{url:m.url})).content
   assert(typeof body==='string'&&body.length>0,'Incomplete download')
   // Only data in a new workspace text file. No command interpolation of chat text.
   let file='work/receive-'+r.hash+'-'+Date.now()+'.txt'
   await tools.apply_patch('*** Begin Patch\n*** Add File: '+file+'\n'+body.replace(/\r/g,'').split('\n').map(x=>'+'+x).join('\n')+'\n*** End Patch')
   local=await scan(" -ImportFile '"+file+"' -RemoteName '"+r.name+"'")
   assert(local.get(key)?.name===r.name,'Import not confirmed')
   pulled++
 }
 if(!restoreTest)for(let [key,l] of local){
   let old=remote.get(key)
   if(old?.name===l.name)continue
   if(old){assert(l.time>old.time,'Cloud newer');await verify(old)}
   let res=await drive('upload_file',{file_uri:l.path,file_name:l.name,parent_folder_id:folder,mime_type:'text/plain'})
   assert(res.success&&res.id,'Upload failed')
   await verify({...l,id:res.id});pushed++
 }
 return {pulled,pushed,unchanged,total:local.size}
}