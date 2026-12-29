import {waitForEvenAppBridge} from '@evenrealities/even_hub_sdk'
import {pagesOf,glasses,frameText,pageForPosition} from './display.js'
import {seal,open} from './wire.js'
const $=id=>document.getElementById(id)
let revision='',pages=[],index=0,sig='',position,device,hidden=false
function render(){
 const page=pages[index]
 if(!page)return
 $('title').textContent=page.title
 $('body').textContent=page.body
 $('evidence').hidden=!page.contextLabel
 $('contextLabel').textContent=page.contextLabel??''
 $('context').textContent=page.context??''
 $('controls').hidden=pages.length<2
 if(page.questionNumber)position={questionNumber:page.questionNumber,part:page.part}
 // Track the highest number received, independent of which question is visible.
 if(device)void device.write(frameText(page),pages[0].questionNumber)
}
function move(by){
 device?.cancelMove()
 if(pages.length){index=(index+by+pages.length)%pages.length;render()}
}
$('prev').onclick=()=>move(-1);$('next').onclick=()=>move(1)
// Swift may serialize identical items in a different key order on each poll.
function show(state,items=[],signature=state){
 if(signature!==sig){
  sig=signature
  pages=pagesOf({state,items})
  if(state==='demo'||state==='pair')position=undefined
  index=device?.shouldWake(pages[0].questionNumber)?0:pageForPosition(pages,position)
 }
 render()
}


 $('title').textContent='Mac 연결 확인 중'
 $('body').textContent='연결이 지연되면 Mac의 연결 상태를 확인하세요.'
 const bootTimer=setTimeout(()=>{if(!device)$('device').textContent='G2 응답 없음 · 안경 연결 후 QR을 다시 스캔하세요.'},5000)
 function initBridge(){return Promise.resolve().then(()=>waitForEvenAppBridge()).then(bridge=>{
 clearTimeout(bootTimer);
 device=glasses(bridge,move,ok=>{
  $('device').textContent=ok?(hidden?'G2 질문 숨김':'G2 화면 요청 성공'):'G2 표시 재시도 중'
 },value=>{
  hidden=value
  $('visibility').textContent=hidden?'안경에 다시 표시':'안경에서 숨기기'
 })
 $('tools').hidden=false
 $('visibility').onclick=()=>device.toggle()
 $('exit').onclick=()=>bridge.shutDownPageContainer(1)
 if(!pages.length)void device.write('SONAR     /     Mac 연결 확인 중')
 else render()
}).catch(()=>{$('device').textContent='Even Realities 앱에서 열어 주세요.'})}
const raw=location.hash.slice(1)
const key=/^[a-f0-9]{64}$/.test(raw)?Uint8Array.from(raw.match(/../g),n=>parseInt(n,16)):null
async function poll(){
 if(!key){show('pair');return}
 const controller=new AbortController(),timer=setTimeout(()=>controller.abort(),3200)
 try{
  const challenge=Array.from(crypto.getRandomValues(new Uint8Array(16)),b=>b.toString(16).padStart(2,'0')).join('')
  const res=await fetch('/next',{method:'POST',cache:'no-store',signal:controller.signal,body:seal({challenge,bridge:!!device,hidden,rendered:device?.ok()??false,revision},key)})
  if(res.status===403){show('pair');return}
  if(!res.ok)throw Error()
  const frame=open(new Uint8Array(await res.arrayBuffer()),key)
  if(frame.challenge!==challenge)throw Error()
  revision=frame.revision;show(frame.state,frame.items,revision)
 }catch{show('offline')}
 finally{clearTimeout(timer);setTimeout(poll,1200)}
}
void initBridge()
poll()
