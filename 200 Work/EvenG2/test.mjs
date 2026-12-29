import {Sys_ItemEvent,Text_ItemEvent} from '@evenrealities/even_hub_sdk'
import assert from 'node:assert/strict'
import {execFileSync,spawn} from 'node:child_process'
import {readFileSync,mkdtempSync,rmSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {once} from 'node:events'
import {seal,open} from './wire.js'
import {glasses,frameText,pagesOf,pageForPosition} from './display.js'

const dir=mkdtempSync(tmpdir()+'/sonar-test-')
let server
try{
 const binary=dir+'/fixture'
 execFileSync('swiftc',['-parse-as-library','../../EvenG2Server.swift','ServerFixture.swift','-o',binary])
 server=spawn(binary,['even-g2.html'])
 const [chunk]=await once(server.stdout,'data',{signal:AbortSignal.timeout(8000)})
 const url=new URL(chunk.toString().trim())
 const key=Buffer.from(url.hash.slice(1),'hex')
 assert.equal(key.length,32)
 const get=await fetch(url.origin)
 assert.equal(get.status,200)
 assert.equal(await get.text(),readFileSync('even-g2.html','utf8'))
 assert.equal((await fetch(url.origin+'/config.json')).status,404)
 const challenge='a'.repeat(32)
 const payload={challenge,bridge:true,rendered:false,hidden:false,revision:''}
 const post=(key,origin=url.origin)=>fetch(url.origin+'/next',{method:'POST',headers:{Origin:origin},body:seal(payload,key)})
 assert.equal((await post(key,'https://example.org')).status,403)
 assert.equal((await post(crypto.getRandomValues(new Uint8Array(32)))).status,403)
 const res=await post(key)
 assert.equal(res.status,200)
 const data=open(new Uint8Array(await res.arrayBuffer()),key)
 assert.equal(data.challenge,challenge)
 // Polling an unchanged list must keep the revision used for page selection.
 const again=await post(key)
 const repeated=open(new Uint8Array(await again.arrayBuffer()),key)
 assert.ok(data.revision)
 assert.equal(repeated.revision,data.revision)
 assert.deepEqual(repeated.items,data.items)
 const pages=pagesOf(data)
 assert.equal(pages.length,10)
 for(const [i,p] of pages.entries()){
  const n=10-i
  assert.equal(p.questionNumber,n)
  assert.equal(frameText(p),'추천 질문 '+n+'번\n질문 '+n+'번입니다.\n\n강의에서 나온 말\n연결된 강의 발언 '+n+'번입니다.')
 }
 // Gaps and a rolling ten-item window must not renumber the remaining questions.
 const sparse=pagesOf({state:'live',items:[data.items[2],data.items[3],data.items[5]]})
 assert.deepEqual(sparse.map(p=>p.title),['추천 질문 8번','추천 질문 7번','추천 질문 5번'])
 const long=pagesOf({state:'live',items:[{...data.items[0],n:103,text:'긴 질문입니다. '.repeat(30)}]})
 assert.ok(long.length>1)
 long.forEach((p,i)=>assert.equal(p.title,'추천 질문 103번  ·  '+(i+1)+'/'+long.length+'쪽'))
 assert.equal(pagesOf({state:'demo',items:[data.items[0]]})[0].title,'예시 질문')
 const inserted=pagesOf({state:'live',items:[{...data.items[0],n:104}]})
 const expanded=[...inserted,...long,...sparse]
 assert.equal(pageForPosition(expanded,long[1]),2,'keep page after insert')
 assert.equal(pageForPosition(expanded,sparse[1]),long.length+2,'keep question after edit')
 assert.equal(pageForPosition([inserted[0],long[0]],long[1]),1,'clamp shortened question')
 assert.equal(pageForPosition(sparse,long[1]),0,'removed question')
 let listener,hidden=false,exits=0,moves=0
 const draws=[]
 const device=glasses({
  onEvenHubEvent:cb=>listener=cb,
  createStartUpPageContainer:async p=>{draws.push(p.textObject[0].content);return 0},
  textContainerUpgrade:async p=>{draws.push(p.content);return true},
  shutDownPageContainer:()=>exits++
 },delta=>moves+=delta,()=>{},value=>hidden=value)
 const draw=page=>device.write(frameText(page),page.questionNumber)
 await draw(pages[0])
 const ring=()=>listener({sysEvent:{eventType:3,eventSource:2}})
 const wait=ms=>new Promise(resolve=>setTimeout(resolve,ms))
 const tap=()=>listener({sysEvent:{eventType:0,eventSource:2}})
 // Event kind 0 is a valid click. Missing/unknown kinds are not clicks.
 listener({sysEvent:Sys_ItemEvent.fromJson({})})
 listener({textEvent:Text_ItemEvent.fromJson({containerID:1})})
 listener({sysEvent:Sys_ItemEvent.fromJson({eventType:555})})
 listener({textEvent:{containerID:2,eventType:0}})
 await wait(400)
 assert.equal(moves,0,'untyped or foreign input must not move')
 tap()
 listener({textEvent:{eventType:0,containerID:1}})
 listener({sysEvent:{eventType:2}})
 await wait(550)
 assert.equal(moves,1,'one tap across several callbacks')
 moves=0
 tap()
 await wait(65)
 ring()
 listener({textEvent:{eventType:3}})
 await wait(550)
 assert.equal(moves,0,'double tap cancels pending single')
 assert.ok(hidden,'duplicate double tap must not restore')
 ring()
 await wait(550)
 assert.ok(!hidden)
 tap()
 listener({sysEvent:{eventType:5}})
 tap()
 listener({sysEvent:{eventType:4}})
 tap()
 await wait(550)
 assert.equal(moves,0,'no stale taps on foreground')
 listener({textEvent:{eventType:1,containerID:1}})
 listener({textEvent:{eventType:1,containerID:1}})
 await wait(550)
 assert.equal(moves,-1,'one swipe')
 moves=0
 draws.length=1
 ring()
 await draw(pages[1])
 listener({sysEvent:{eventType:0}})
 listener({sysEvent:{eventType:4}})
 await new Promise(resolve=>setImmediate(resolve))
 assert.ok(hidden)
 assert.equal(moves,0)
 assert.ok(draws.slice(1).every(s=>s.trim()===''))
 await wait(550)
 ring()
 assert.equal(draws.at(-1),frameText(pages[1]))
 assert.equal(exits,0)
 await wait(550)
 listener({textEvent:{eventType:3}})
 assert.ok(hidden)
 // The user hid an older page. Replacing the context or reconnecting must not wake it.
 const changed={...data.items[0],context:'수정된 근거입니다.'}
 const pageFor=items=>pagesOf({state:'live',items})[0]
 const blankFrom=draws.length
 await draw(pageFor([changed]))
 await draw(pagesOf({state:'offline',items:[]})[0])
 await draw(pagesOf({state:'waiting',items:[]})[0])
 await draw(pages[0])
 assert.ok(hidden && draws.slice(blankFrom).every(text=>text.trim()===''))
 // Ten items before and after. The newest of several arrivals wins.
 const newer={...changed,n:11,text:'새 질문입니다.'}
 const newest={...changed,n:12,text:'가장 최신 질문입니다.',context:'최신 근거입니다.'}
 const arrival=pageFor([newest,newer,...data.items.slice(0,8)])
 assert.ok(device.shouldWake(arrival.questionNumber))
 await draw(arrival)
 assert.ok(!hidden)
 assert.equal(draws.at(-1),'추천 질문 12번\n가장 최신 질문입니다.\n\n강의에서 나온 말\n최신 근거입니다.')
 await wait(550)
 ring()
 await draw(arrival)
 await draw(pageFor([newer]))
 await draw(arrival)
 assert.ok(hidden && draws.at(-1).trim()==='')
 await draw(pageFor([{...newest,n:13,text:'다음 질문입니다.'}]))
 assert.ok(!hidden && draws.at(-1).includes('다음 질문입니다.'))
 // A deliberate hide from the phone stays in effect until manually restored.
 await device.toggle()
 await draw(pageFor([{...newest,n:14}]))
 assert.ok(hidden)
 await device.toggle()
 assert.ok(!hidden)
 await wait(550)
 listener({sysEvent:{eventType:3,eventSource:1}})
 assert.equal(exits,1)
 console.log('PASS input filtering, duplicate taps, double tap, foreground, swipe, position, local server, authentication, 10 Sonar numbers and pairs, gaps, pagination, spacing, ring hide, new-question wake, repeats, reconnect, phone hide, exit')
}finally{
 server?.kill()
 rmSync(dir,{recursive:true,force:true})
}
