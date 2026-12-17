import test from 'node:test'
import assert from 'node:assert/strict'
import {createServer} from 'node:http'
import {once} from 'node:events'
import {mkdtempSync,rmSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {join} from 'node:path'
import {Cinema} from './catalog.mjs'
import {identify,label,nfo} from './match.mjs'
import {gateway} from './player.mjs'

test('TV seasons, movie years and XML escapes',()=>{
    assert.equal(label(identify('/剧集/Season 2/03.mkv')),'S02E03')
    assert.equal(label(identify('/剧集/测试 第3季第12集.mp4')),'S03E12')
    assert.equal(identify('/电影/宇宙.2023.4K.mkv').year,'2023')
    const m=identify('/剧集/abc.S02E12.mkv','<episodedetails><showtitle>A &amp; B</showtitle></episodedetails>')
    assert.equal(identify('/x.mkv',nfo(m)).title,'A & B')
})
test('multiple roots, durable jobs, non-destructive previews, range and auth boundaries',async t=>{
    const db=mkdtempSync(join(tmpdir(),'old-cinema-'))
    let broken=false,puts=0,upstreamAuth=false,expired=0
    const video={name:'星际穿越.2014.1080p.mkv',size:1000,modified:'2024-01-01'}
    const files=[video,{name:'星际穿越.2014.1080p.zh.srt',size:10}]
    const cdn=createServer((req,res)=>{
        if(req.headers.authorization)upstreamAuth=true
        if(req.url==='/stale'){expired++;res.writeHead(403).end();return}
        res.writeHead(req.headers.range?206:200,{'Content-Range':'bytes 0-2/1000'}).end('abc')
    })
    cdn.listen(0,'127.0.0.1');await once(cdn,'listening')
    const media='http://127.0.0.1:'+cdn.address().port
    const srv=createServer(async(req,res)=>{
        if(req.headers.authorization!=='abc'){res.writeHead(401).end();return}
        if(req.url.startsWith('/d/')){res.writeHead(302,{location:media+'/ok'}).end();return}
        let body=''
        for await(const c of req)body+=c
        if(req.url.endsWith('/put')){puts++;res.end('{"code":200}');return}
        let {path}=JSON.parse(body)
        if(req.url.endsWith('/get')){res.end(JSON.stringify({code:200,data:{raw_url:media+'/stale'}}));return}
        if(broken){res.writeHead(500).end();return}
        let content=path==='/B'?[{...video,name:'星际穿越.2014.4K.mkv'}]:files
        res.end(JSON.stringify({code:200,data:{content,total:content.length,write:true}}))
    })
    srv.listen(0,'127.0.0.1');await once(srv,'listening')
    const site={id:'a',url:'http://127.0.0.1:'+srv.address().port,root:'/',token:'abc',name:'Cloud',protected:[]}
    const input={db,sites:[site],site:'a',path:'/A',op:'add'}
    const app=new Cinema(input)
    t.after(()=>{app.db.close();srv.close();cdn.close();rmSync(db,{recursive:true,force:true})})
    const run=fields=>{app.q={...input,...fields};return app.execute()}
    const first=await run({})
    const id=first.items[0].id
    assert.equal(app.find(id).m.subs.length,1)
    const both=await run({path:'/B'})
    assert.equal(both.total,1)
    assert.equal((await run({group:both.items[0].group,op:'list'})).total,2)
    assert.equal((await run({filter:'多版本',op:'list'})).total,1)
    await assert.rejects(run({path:'/A/overlap'}))
    broken=true
    await assert.rejects(run({op:'rescan',id:first.roots[0].id}))
    assert.equal(app.list().roots[0].count,1)
    assert.equal(app.find(id).m.title,'星际穿越')
    broken=false
    await run({op:'scan',id:first.roots[0].id})
    const q={op:'organize',value:'nfo',ids:[id]}
    const {plan}=await run(q)
    assert.equal(puts,0)
    assert.ok(plan.endsWith('.nfo'))
    await assert.rejects(run({...q,confirm:'tampered'}))
    site.protected=['/A']
    await assert.rejects(run({...q,confirm:plan}))
    site.protected=[]
    await run({...q,confirm:plan})
    assert.equal(puts,1)
    files.push({name:'星际穿越.2014.1080p.nfo'})
    await assert.rejects(run({...q,confirm:plan}))
    assert.equal(puts,1)
    const proxy=await gateway(site,[app.find(id).path])
    try{
        const r=await fetch(proxy.urls[0],{headers:{range:'bytes=0-2'}})
        assert.equal(r.status,206)
        assert.equal(await r.text(),'abc')
        assert.equal(expired,1)
        assert.equal(upstreamAuth,false)
        assert.equal((await fetch(proxy.urls[0]+'x')).status,404)
    }finally{proxy.close()}
    await run({op:'remove',id:first.roots[0].id})
    assert.throws(()=>app.find(id))
})
