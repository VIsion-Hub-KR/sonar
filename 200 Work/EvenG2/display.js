import {EventSourceType,OsEventTypeList} from '@evenrealities/even_hub_sdk'
import {measureTextWrap} from '@evenrealities/pretext'
const lines=text=>measureTextWrap(text,510).lineCount
export function paginate(text,maxLines=5){
 const units=Array.from(text),pages=[]
 while(units.length){
  let lo=1,hi=Math.min(160,units.length)
  while(lo<hi){
   const mid=Math.ceil((lo+hi)/2)
   if(lines(units.slice(0,mid).join(''))<=maxLines)lo=mid
   else hi=mid-1
  }
  const space=units.slice(0,lo).lastIndexOf(' ')
  if(lo<units.length&&space>lo*.72)lo=space+1
  pages.push(units.splice(0,lo).join(''))
 }
 return pages
}
export const labels={demo:'예시 질문',live:'추천 질문',idle:'녹음 대기',waiting:'질문 대기',error:'Sonar 확인',offline:'연결 끊김',pair:'다시 연결'}
const hints={idle:'Sonar에서 녹음을 시작하세요.',waiting:'새 추천 질문을 기다리고 있습니다.',error:'Mac에서 Sonar 기록을 확인하세요.',offline:'Mac과 같은 Wi-Fi에 연결하세요.',pair:'Mac의 QR 코드를 다시 스캔하세요.'}
const contextLabels={speech:'강의에서 나온 말',screen:'화면에 나온 내용',mixed:'강의와 화면 내용'}
export function frameText(page){
 const {title,body,contextLabel,context}=page
 return title+'\n'+body+(contextLabel?'\n\n'+contextLabel+'\n'+context:'')
}
export function pagesOf(frame){
 if(!frame.items.length)return [{title:labels[frame.state],body:hints[frame.state]}]
 return frame.items.flatMap(q=>{
  // A question keeps its Sonar number when others are answered or leave the list.
  const questionNumber=frame.state==='live'?q.n:0
  const title=labels[frame.state]+(questionNumber>0?' '+questionNumber+'번':'')
  const contextLabel=contextLabels[q.kind]??'강의에서 나온 말'
  const text=q.context||'연결된 발언 없음'
  // Nine lines (243px) including two headings and one blank line in the 250px container.
  const questionLines=Math.max(3,6-lines(text))
  const bodies=paginate(q.text,questionLines)
  const contexts=paginate(text,6-Math.min(lines(q.text),questionLines))
  const count=Math.max(bodies.length,contexts.length)
  return Array.from({length:count},(_,j)=>({
   questionNumber,part:j,
   title:title+(count>1?'  ·  '+(j+1)+'/'+count+'쪽':''),
   body:bodies[Math.min(j,bodies.length-1)].trim(),
   contextLabel,context:contexts[Math.min(j,contexts.length-1)].trim()
  }))
 })
}
// Keep the logical question and subpage, even after inserts or a temporary disconnect.
export function pageForPosition(pages,position){
 if(!position)return 0
 const first=pages.findIndex(p=>p.questionNumber===position.questionNumber)
 if(first<0)return 0
 let i=first
 while(i-first<position.part&&pages[i+1]?.questionNumber===position.questionNumber)i++
 return i
}
export function glasses(bridge,events,onChange,onVisibility){
 // Sonar assigns increasing numbers, even as older items leave the ten-question list.
 let newest=0,wakeOnQuestion=false
 let hidden=false,current='',ready=false,last='',next='',writing=false,failed=false
 async function flush(){
  if(writing||next===last)return
  writing=true
  const watchdog=setTimeout(()=>onChange(false),5000)
  const content=next, id={containerID:1,containerName:'sonar'}
  try{
   if(!ready){
    const page={containerTotalNum:1,textObject:[{...id,xPosition:14,yPosition:22,width:548,height:250,paddingLength:0,isEventCapture:1,content}]}
    if(await bridge.createStartUpPageContainer(page)!==0)throw Error('create')
    ready=true
   }else if(!await bridge.textContainerUpgrade({...id,content}))throw Error('update')
   last=content;failed=false
  }catch{failed=true}
  finally{clearTimeout(watchdog);writing=false;onChange(!failed);if(next!==content)void flush()}
 }
 // One gesture may arrive through both the text and system channels.
 // Delay a single tap so an explicit double tap can cancel it.
 const gestureGap=500,singleDelay=320
 let pending,blockedUntil=0,lastDouble=-Infinity,foreground=true
 function cancelMove(){
  clearTimeout(pending)
  pending=undefined
 }
 bridge.onEvenHubEvent(e=>{
  const ev=e.sysEvent?.eventType!=null?e.sysEvent:e.textEvent
  if(!ev||ev.eventType==null)return // 0 is CLICK, never a default for missing data.
  if(ev.containerID!=null&&ev.containerID!==1)return
  if(ev.containerName&&ev.containerName!=='sonar')return
  const t=ev.eventType,now=performance.now()
  if(t===OsEventTypeList.FOREGROUND_ENTER_EVENT||t===OsEventTypeList.FOREGROUND_EXIT_EVENT){
   cancelMove()
   foreground=t===OsEventTypeList.FOREGROUND_ENTER_EVENT
   blockedUntil=now+gestureGap
   if(foreground){last='';void flush()}
   return
  }
  if(!foreground||!ready)return
  if(t===OsEventTypeList.DOUBLE_CLICK_EVENT){
   cancelMove()
   if(now-lastDouble<gestureGap)return
   lastDouble=now
   blockedUntil=now+gestureGap
   // Older bridges deliver only a text event, without the input source.
   if(ev.eventSource===EventSourceType.TOUCH_EVENT_FROM_GLASSES_R||
      ev.eventSource===EventSourceType.TOUCH_EVENT_FROM_GLASSES_L)void bridge.shutDownPageContainer(1)
   else toggle(true)
   return
  }
  if(hidden||now<blockedUntil||pending!==undefined)return
  if(t!==OsEventTypeList.CLICK_EVENT&&t!==OsEventTypeList.SCROLL_TOP_EVENT&&
     t!==OsEventTypeList.SCROLL_BOTTOM_EVENT)return
  blockedUntil=now+gestureGap
  pending=setTimeout(()=>{
   pending=undefined
   if(!hidden&&foreground&&performance.now()-now<1000)events(t===OsEventTypeList.SCROLL_TOP_EVENT?-1:1)
  },singleDelay)
 })
 function shouldWake(number){return hidden&&wakeOnQuestion&&number>newest}
 // Keep the event container alive and replace its entire text with a blank.
 function write(content,questionNumber=0){
  current=content
  if(shouldWake(questionNumber))setHidden(false)
  newest=Math.max(newest,questionNumber)
  next=hidden?' ':content
  return flush()
 }
 function setHidden(value){
  cancelMove()
  hidden=value
  onVisibility(hidden)
 }
 function toggle(fromRing=false){
  wakeOnQuestion=fromRing
  setHidden(!hidden)
  return write(current)
 }
 return {write,toggle,cancelMove,shouldWake,ok(){return ready&&!failed&&last===next}}
}
