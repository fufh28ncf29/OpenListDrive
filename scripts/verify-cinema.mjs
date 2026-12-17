// Executed with the packaged runtime, against an isolated OpenList Local mount.
import assert from 'node:assert/strict'
import {spawn,execFileSync} from 'node:child_process'
import {once} from 'node:events'
import {createServer} from 'node:net'
import {readFileSync,writeFileSync,mkdirSync,mkdtempSync,existsSync,rmSync} from 'node:fs'
import {join} from 'node:path'
import {pathToFileURL} from 'node:url'
import {tmpdir} from 'node:os'
import {setTimeout as wait} from 'node:timers/promises'

const [home,bin]=process.argv.slice(2)
const {Cinema}=await import(pathToFileURL(join(home,'catalog.mjs')))
const {play}=await import(pathToFileURL(join(home,'player.mjs')))
const tmp=mkdtempSync(join(tmpdir(),'drive-live-')),data=join(tmp,'data'),mount=join(tmp,'videos')
mkdirSync(data);mkdirSync(mount)
const tcp=createServer()
tcp.listen(0,'127.0.0.1')
await once(tcp,'listening')
const port=tcp.address().port
tcp.close()
const password=crypto.randomUUID()+'!Ab4'
const url='http://127.0.0.1:'+port
const env={...process.env,OPENLIST_ADMIN_PASSWORD:password}
execFileSync(bin,['admin','set',password,'--data',data],{env,cwd:tmp,stdio:'ignore',timeout:20000})
const cfg=join(data,'config.json')
const settings=JSON.parse(readFileSync(cfg))
Object.assign(settings.scheme,{address:'127.0.0.1',http_port:port,https_port:-1})
writeFileSync(cfg,JSON.stringify(settings))
const server=spawn(bin,['server','--data',data],{env,cwd:tmp,stdio:'ignore'})
let app
try {
    for(let i=0;i<100;i++) {
        try {if((await fetch(url+'/ping')).ok)break} catch {}
        await wait(150)
    }
    async function post(route,body,token=''){
        const response=await fetch(url+'/api/'+route,{method:'POST',headers:{Authorization:token,'Content-Type':'application/json'},body:JSON.stringify(body)})
        const result=await response.json()
        assert.equal(result.code,200,route+' failed: '+result.code)
        return result.data
    }
    const {token}=await post('auth/login',{username:'admin',password})
    // A short PCM stream inside a video-named fixture exercises actual mpv probing and EOF.
    const dataLen=8000*2*3,buf=Buffer.alloc(44+dataLen)
    buf.write('RIFF');buf.writeUInt32LE(36+dataLen,4);buf.write('WAVEfmt ',8);buf.writeUInt32LE(16,16)
    buf.writeUInt16LE(1,20);buf.writeUInt16LE(1,22);buf.writeUInt32LE(8000,24)
    buf.writeUInt32LE(16000,28);buf.writeUInt16LE(2,32);buf.writeUInt16LE(16,34)
    buf.write('data',36);buf.writeUInt32LE(dataLen,40)
    writeFileSync(join(mount,'测试片.2024.mp4'),buf)
    await post('admin/storage/create',{mount_path:'/Media',driver:'Local',cache_expiration:0,
        addition:JSON.stringify({root_folder_path:mount})},token)
    const site={id:'test',url,token,root:'/',user:'admin',name:'test',protected:[]}
    const q={sites:[site],site:'test',db:tmp,op:'add',path:'/Media'}
    app=new Cinema(q)
    const result=await app.execute()
    assert.equal(result.total,1)
    const id=result.items[0].id
    const row=app.find(id)
    console.log('Verified real OpenList scan')
    let ended=false
    await play(site,row,(pos,duration,eof)=>{ if(eof)ended=true },true)
    assert.ok(ended,'Expected mpv EOF via Lua')
    console.log('Verified packaged mpv playback and progress via private proxy')
    const preview=await app.organize([row],'nfo','')
    await app.organize([row],'nfo',preview)
    assert.ok(existsSync(join(mount,'测试片.2024.nfo')))
    console.log('Verified explicit NFO upload on test mount')
} finally {
    app?.db.close()
    if(server.exitCode===null){const closed=once(server,'exit');server.kill();await closed}
    rmSync(tmp,{recursive:true,force:true,maxRetries:4})
}
