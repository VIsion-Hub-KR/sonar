// Search uses UTF-16 offsets, the same coordinate system as NSString/NSRange.
// CSS Highlight ranges leave editor history, text selection and audio links intact.
(() => {
 let nodes=[];
 const root=()=>document.getElementById('note')||document.querySelector('.ProseMirror');
 window.lectureFindClear=()=>{
  if(globalThis.CSS?.highlights){CSS.highlights.delete('lecture-find');CSS.highlights.delete('lecture-find-current');}
 };
 window.lectureFindSnapshot=()=>{
  nodes=[];let text='',lastBlock=null;
  const element=root();if(!element)return '';
  const walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT);
  for(let node;(node=walker.nextNode());){
   const parent=node.parentElement;if(!parent||parent.closest('script,style,button,[hidden],[aria-hidden="true"]'))continue;
   const block=parent.closest('h1,h2,h3,h4,h5,h6,p,li,pre,td,th,blockquote');
   if(lastBlock&&block!==lastBlock&&text&&!text.endsWith('\n'))text+='\n';
   const start=text.length;text+=node.data;nodes.push({node,start,end:text.length});lastBlock=block;
  }
  return text;
 };
 const rangeFor=match=>{
  const end=match.location+match.length;
  const first=nodes.find(n=>n.start<=match.location&&n.end>match.location);
  const last=nodes.find(n=>n.start<end&&n.end>=end);
  if(!first||!last||!first.node.isConnected||!last.node.isConnected)return null;
  const range=document.createRange();range.setStart(first.node,match.location-first.start);range.setEnd(last.node,end-last.start);return range;
 };
 window.lectureFindPaint=(matches,active,reveal)=>{
  window.lectureFindClear();
  if(!globalThis.CSS?.highlights||typeof Highlight==='undefined')throw new Error('이 WebKit에서 검색 강조를 지원하지 않습니다.');
  const all=new Highlight();
  // Bound painting work on very large transcripts; navigation still covers every result.
  for(const match of matches.slice(0,2000)){const range=rangeFor(match);if(range)all.add(range);}
  CSS.highlights.set('lecture-find',all);
  const selected=matches[active],range=selected&&rangeFor(selected);
  if(!range)return;
  CSS.highlights.set('lecture-find-current',new Highlight(range));
  if(reveal){
   // A result may be inside a horizontally scrolling code block or table.
   for(let parent=range.startContainer.parentElement;parent&&parent!==document.body;parent=parent.parentElement){
    const box=range.getBoundingClientRect(),bounds=parent.getBoundingClientRect();
    if(parent.scrollWidth>parent.clientWidth&&/auto|scroll/.test(getComputedStyle(parent).overflowX)&&
       (box.left<bounds.left||box.right>bounds.right))parent.scrollLeft+=box.left-bounds.left-parent.clientWidth/2;
   }
   const box=range.getBoundingClientRect();
   let scroll=range.startContainer.parentElement;
   while(scroll&&scroll!==document.body){
    if(scroll.scrollHeight>scroll.clientHeight&&/auto|scroll/.test(getComputedStyle(scroll).overflowY))break;
    scroll=scroll.parentElement;
   }
   if(scroll&&scroll!==document.body){const bounds=scroll.getBoundingClientRect();scroll.scrollTop+=box.top-bounds.top-scroll.clientHeight/2;}
   else window.scrollBy(0,box.top-window.innerHeight/2);
  }
 };
 const style=document.createElement('style');
 style.textContent='::highlight(lecture-find){background:#f4df79;color:#17291f}::highlight(lecture-find-current){background:#ffac44;color:#17291f}';
 document.head.append(style);
})();
