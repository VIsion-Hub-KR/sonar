import {handleNoteBlockKey,noteArrowRule} from './note-blocks.js';
import { CrepeBuilder } from '@milkdown/crepe/builder';
import { listItem } from '@milkdown/crepe/feature/list-item';
import { linkTooltip } from '@milkdown/crepe/feature/link-tooltip';
import { blockEdit } from '@milkdown/crepe/feature/block-edit';
import { placeholder } from '@milkdown/crepe/feature/placeholder';
import { toolbar } from '@milkdown/crepe/feature/toolbar';
import { table } from '@milkdown/crepe/feature/table';
import { topBar } from '@milkdown/crepe/feature/top-bar';
import { editorViewCtx } from '@milkdown/kit/core';
import { trailingConfig } from '@milkdown/kit/plugin/trailing';
import { undo, redo, undoDepth, closeHistory, isHistoryTransaction } from '@milkdown/kit/prose/history';
import '@milkdown/crepe/theme/common/prosemirror.css';
import '@milkdown/crepe/theme/common/reset.css';
import '@milkdown/crepe/theme/common/block-edit.css';
import '@milkdown/crepe/theme/common/link-tooltip.css';
import '@milkdown/crepe/theme/common/list-item.css';
import '@milkdown/crepe/theme/common/placeholder.css';
import '@milkdown/crepe/theme/common/toolbar.css';
import '@milkdown/crepe/theme/common/table.css';
import '@milkdown/crepe/theme/common/top-bar.css';
import '@milkdown/crepe/theme/frame.css';
import './editor.css';

const send = (kind, value) => window.webkit?.messageHandlers?.lectureEditor?.postMessage({kind,...value});
const makeEditor = async (root, markdown, onChange, notes=false) => {
 let mounting=true;
 const editor=new CrepeBuilder({root,defaultValue:markdown})
 .addFeature(listItem)
 .addFeature(linkTooltip)
 .addFeature(blockEdit, {
  textGroup:{label:'텍스트',text:{label:'본문'},h1:{label:'제목 1'},h2:{label:'제목 2'},h3:{label:'제목 3'},h4:{label:'제목 4'},h5:null,h6:null,quote:{label:'인용'},divider:{label:'구분선'}},
  listGroup:{label:'목록',bulletList:{label:'글머리 목록'},orderedList:{label:'번호 목록'},taskList:{label:'할 일 목록'}},
  advancedGroup:{label:'추가',image:null,codeBlock:{label:'코드'},table:{label:'표'},math:null}
 })
 .addFeature(placeholder,{text:notes?'떠오르는 아이디어를 기록하세요. / 로 서식을 추가합니다.':'여기를 클릭해 강의 내용을 정리하세요. / 로 블록을 추가할 수 있습니다.',mode:notes?'doc':'block'})
 .addFeature(toolbar,{boldLabel:'굵게',italicLabel:'기울임',codeLabel:'코드',linkLabel:'링크',strikethroughLabel:'취소선'})
 .addFeature(table);
 // A list must be allowed to end a memo. Otherwise Backspace deletes the
 // last blank paragraph only for the trailing plugin to insert it again.
 if(notes) editor.editor.config(ctx=>ctx.update(trailingConfig.key,config=>({
  ...config,shouldAppend:(node,state)=>!['bullet_list','ordered_list'].includes(node?.type.name) && config.shouldAppend(node,state)
 })));
 if(!notes) editor.addFeature(topBar,{headingOptions:[{label:'본문',level:null},{label:'제목 1',level:1},{label:'제목 2',level:2},{label:'제목 3',level:3},{label:'제목 4',level:4}]});
 if(!notes) editor.on(listener=>listener.updated(()=>{
  if(!mounting) onChange(editor.getMarkdown());
 }));
 if(notes) editor.editor.use(noteArrowRule);
 await editor.create();
 mounting=false;
 const content=(typeof root==='string'?document.querySelector(root):root)?.querySelector('.ProseMirror');
 if(content){content.setAttribute('aria-label',notes?'개인 메모 마크다운 편집기':'강의 문서 편집기');content.setAttribute('role','textbox');content.setAttribute('aria-multiline','true');}
 return editor;
};
window.createLectureEditor = async markdown => {
 window.lectureEditor=await makeEditor('#editor',markdown,markdown=>send('change',{markdown}));
 send('ready',{});
 return true;
};

// A single WebView owns the note canvas. Each timestamped block has a small
// ProseMirror editor; model updates never replace an active editor's document.
const noteEditors=new Map();
let lastFocusedNote=null;
let notesMounted=false, historyApplying=false, historyPending=null, pendingFocus=null;
const noteUndo=[],noteRedo=[];
// ProseMirror renders every keystroke immediately. Serialize only a settled
// draft, once, and wait for Korean IME composition to finish.
const flushNote=(id,item,force=false)=>{
 clearTimeout(item.saveTimer);clearTimeout(item.maxTimer);
 item.saveTimer=null;item.maxTimer=null;
 if(!item.active || !item.dirty)return item.markdown;
 if(item.view.composing && !force){scheduleNote(id,item);return item.markdown;}
 item.dirty=false;
 const markdown=item.editor.getMarkdown();
 if(markdown!==item.markdown){item.markdown=markdown;send('note-change',{id,markdown});}
 return markdown;
};
const scheduleNote=(id,item)=>{
 item.dirty=true;
 clearTimeout(item.saveTimer);
 item.saveTimer=setTimeout(()=>flushNote(id,item),120);
 if(!item.maxTimer)item.maxTimer=setTimeout(()=>flushNote(id,item),400);
};
const flushNotes=()=>{
 for(const [id,item] of noteEditors)flushNote(id,item,true);
};
const closeNoteHistory=()=>{
 for(const item of noteEditors.values()) if(item.view) item.view.dispatch(closeHistory(item.view.state.tr));
};
const remember=action=>{
 noteUndo.push(action);if(noteUndo.length>100)noteUndo.shift();noteRedo.length=0;
};
const activeNote=()=>[...noteEditors.entries()].find(([,item])=>item.active && item.card.contains(document.activeElement));
const removeNote=(id,item)=>{
 if(historyPending || !item.active)return;
 flushNotes();
 closeNoteHistory();remember({kind:'delete',id});
 const active=[...document.querySelectorAll('.personal-note')];const index=active.indexOf(item.card);
 pendingFocus=active[index-1]?.dataset.noteId??active[index+1]?.dataset.noteId??'footer';
 historyPending={kind:'delete',id};
 send('note-delete',{id,markdown:item.markdown});
};
const runNoteHistory=redoing=>{
 if(historyPending)return true;
 flushNotes();
 const from=redoing?noteRedo:noteUndo,to=redoing?noteUndo:noteRedo;
 const action=from.at(-1);
 if(!action)return false;
 const item=noteEditors.get(action.id);
 if(!item){from.pop();return runNoteHistory(redoing);}
 closeNoteHistory();
 if(action.kind==='edit'){
  if(!item.active)return false;
  historyApplying=true;
  const done=(redoing?redo:undo)(item.view.state,item.view.dispatch);
  historyApplying=false;
  if(!done){from.pop();return runNoteHistory(redoing);}
  item.view.focus();item.card.scrollIntoView({block:'nearest'});
 }else{
  const restoring=(action.kind==='delete')!==redoing;
  historyPending={kind:restoring?'restore':'delete',id:action.id};
  if(restoring)send('note-restore',{id:action.id});
  else send('note-delete',{id:action.id,markdown:item.markdown});
 }
 from.pop();to.push(action);return true;
};
const observeNote=(id,item)=>{
 item.view=item.editor.editor.action(ctx=>ctx.get(editorViewCtx));
 const view=item.view,dispatch=view.props.dispatchTransaction;
 view.setProps({dispatchTransaction(tr){
  const previous=view.state;
  if(dispatch)dispatch.call(view,tr);else view.updateState(view.state.apply(tr));
  if(previous.doc.eq(view.state.doc))return;
  if(!historyApplying && !isHistoryTransaction(tr) && tr.getMeta('addToHistory')!==false){
   const top=noteUndo.at(-1);
   if(undoDepth(view.state)>undoDepth(previous) || top?.kind!=='edit' || top.id!==id)remember({kind:'edit',id});
   else noteRedo.length=0;
  }
  if(item.active)scheduleNote(id,item);
 }});
 item.mount.addEventListener('focusin',()=>closeNoteHistory());
 item.mount.addEventListener('focusout',()=>flushNote(id,item));
 item.mount.addEventListener('compositionend',()=>{
  clearTimeout(item.saveTimer);item.saveTimer=setTimeout(()=>flushNote(id,item),30);
 });
};
window.syncPersonalNotes = async (notes, focusID=null) => {
 document.body.classList.add('notes-mode');
 const root=document.getElementById('editor');
 let footer=document.getElementById('add-note');
 if(!footer) {
  root.replaceChildren();
  footer=document.createElement('button');footer.id='add-note';footer.type='button';
  footer.textContent='✎  클릭하여 메모하거나 ⌘ ↵ 누르기';
  footer.setAttribute('aria-label','지금 시각에 새 메모 · Command Enter');
  footer.onclick=()=>{flushNotes();send('note-add',{shortcut:false});};root.append(footer);
 }
 const known=new Set(notes.map(note=>note.id));
 for(const [id,item] of noteEditors) if(item.active && !known.has(id)) {
  clearTimeout(item.saveTimer);clearTimeout(item.maxTimer);
  if(lastFocusedNote===id) lastFocusedNote=null;
  item.card.remove();item.active=false;
 }
 for(const [index,note] of notes.entries()) {
  let item=noteEditors.get(note.id);
  if(!item) {
   const card=document.createElement('section');card.className='personal-note';card.dataset.noteId=note.id;
   const time=document.createElement('button');time.type='button';time.className='note-time';
   time.onclick=()=>send('note-source',{id:note.id});
   const header=document.createElement('div');header.className='note-header';
   const remove=document.createElement('button');remove.type='button';remove.className='note-delete';
   remove.title='메모 삭제 · 빈 메모에서 ⌘Backspace';
   remove.innerHTML='<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 6h18M9 6V3h6v3M5 6l1 15h12l1-15M10 10v7M14 10v7"/></svg>';
   remove.onclick=()=>removeNote(note.id,item);
   const mount=document.createElement('div');mount.className='note-editor';header.append(time,remove);card.append(header,mount);
   const next=notes.slice(index+1).map(row=>noteEditors.get(row.id)?.card).find(Boolean);
   root.insertBefore(card,next??footer);
   item={card,time,remove,mount,markdown:note.text,editor:null,view:null,active:true,dirty:false,saveTimer:null,maxTimer:null};noteEditors.set(note.id,item);
   item.editor=await makeEditor(mount,note.text,()=>{},true);
   observeNote(note.id,item);
   if(notesMounted && !historyPending) {closeNoteHistory();remember({kind:'add',id:note.id});}
  }else if(!item.active){
   const next=notes.slice(index+1).map(row=>noteEditors.get(row.id)).find(row=>row?.active);
   root.insertBefore(item.card,next?.card??footer);item.active=true;
   if(historyPending?.id!==note.id){
    for(const stack of [noteUndo,noteRedo])for(let i=stack.length-1;i>=0;i--)if(stack[i].id===note.id && stack[i].kind==='delete')stack.splice(i,1);
   }
  }
  if(item.timeLabel!==note.time){
   item.timeLabel=note.time;
   item.time.textContent='✎  '+note.time;
   item.time.setAttribute('aria-label','메모 시각 '+note.time+' · 전사 연결');
   item.remove.setAttribute('aria-label',note.time+' 메모 삭제');
   item.mount.querySelector('.ProseMirror')?.setAttribute('aria-label',note.time+' 개인 메모 마크다운 편집기');
  }
 }
 if(historyPending && (historyPending.kind==='restore')===known.has(historyPending.id))historyPending=null;
 if(pendingFocus){
  const target=pendingFocus==='footer'?footer:noteEditors.get(pendingFocus)?.mount.querySelector('.ProseMirror');
  pendingFocus=null;target?.focus();
 }
 if(focusID && focusID!==lastFocusedNote) {
  const content=noteEditors.get(focusID)?.mount.querySelector('.ProseMirror');
  if(content){lastFocusedNote=focusID;content.focus();content.scrollIntoView({block:'nearest'});}
 }
 // Keep recently removed editors detached so their text undo history survives
 // block restoration. Bound the cache as well as the cross-block history.
 const archived=[...noteEditors].filter(([,item])=>!item.active);
 for(const [id,item] of archived.slice(0,Math.max(0,archived.length-30))){
  await item.editor.destroy();noteEditors.delete(id);
  for(const stack of [noteUndo,noteRedo])for(let i=stack.length-1;i>=0;i--)if(stack[i].id===id)stack.splice(i,1);
 }
 notesMounted=true;
 window.lectureNotes={getAllMarkdown:()=>{
  flushNotes();
  return Object.fromEntries([...noteEditors].filter(([,item])=>item.active).map(([id,item])=>[id,item.markdown]));
 }};
 return true;
};
window.addEventListener('keydown',event=>{
 if(document.body.classList.contains('notes-mode')){
  const current=activeNote();
  if(current && current[1].view.hasFocus() && handleNoteBlockKey(event,current[1].view)){event.preventDefault();event.stopImmediatePropagation();return;}
 }
 if(!document.body.classList.contains('notes-mode') || !event.metaKey || event.altKey || event.isComposing)return;
 if(event.key==='Backspace' && !event.shiftKey){
  const current=activeNote();
  if(current){
   const [id,item]=current,doc=item.view.state.doc;
   let hasContent=doc.textContent.trim().length>0;
   doc.descendants(node=>{if(node.isLeaf && !node.isText && !node.isTextblock && node.type.name!=='hardbreak')hasContent=true;});
   if(!hasContent){event.preventDefault();event.stopImmediatePropagation();if(!event.repeat)removeNote(id,item);}
  }
 }else if(event.key.toLowerCase()==='z'){
  if(runNoteHistory(event.shiftKey)){event.preventDefault();event.stopImmediatePropagation();}
 }
 if(document.body.classList.contains('notes-mode') && event.metaKey && event.key==='Enter') {
  event.preventDefault();event.stopPropagation();if(!event.repeat){flushNotes();send('note-add',{shortcut:true});}
 }
},true);
// Editing a link never navigates away from the local document.
window.addEventListener('click',event=>{if(event.target.closest('a'))event.preventDefault();});
