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
   questionNumber,
   title:title+(count>1?'  ·  '+(j+1)+'/'+count+'쪽':''),
   body:bodies[Math.min(j,bodies.length-1)].trim(),
   contextLabel,context:contexts[Math.min(j,contexts.length-1)].trim()
  }))
 })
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
 bridge.onEvenHubEvent(e=>{
  const ev=e.textEvent??e.sysEvent
  if(!ev)return
  const t=ev.eventType??0
  if(t===OsEventTypeList.DOUBLE_CLICK_EVENT){
   // Older bridges deliver only a text event, without the input source.
   if(ev.eventSource===EventSourceType.TOUCH_EVENT_FROM_GLASSES_R||
      ev.eventSource===EventSourceType.TOUCH_EVENT_FROM_GLASSES_L)void bridge.shutDownPageContainer(1)
   else toggle(true)
  }
  else if(!hidden&&(t===0||t===2))events(1)
  else if(!hidden&&t===1)events(-1)
  else if(t===4){last='';void flush()}
 })
 // Keep the event container alive and replace its entire text with a blank.
 function write(content,questionNumber=0){
  current=content
  if(questionNumber>newest){
   newest=questionNumber
   if(hidden&&wakeOnQuestion)setHidden(false)
  }
  next=hidden?' ':content
  return flush()
 }
 function setHidden(value){
  hidden=value
  onVisibility(hidden)
 }
 function toggle(fromRing=false){
  wakeOnQuestion=fromRing
  setHidden(!hidden)
  return write(current)
 }
 return {write,toggle,ok(){return ready&&!failed&&last===next}}
}
