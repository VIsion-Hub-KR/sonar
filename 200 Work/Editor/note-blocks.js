import {NodeSelection,TextSelection} from '@milkdown/kit/prose/state';
import {closeHistory} from '@milkdown/kit/prose/history';
import {InputRule} from '@milkdown/kit/prose/inputrules';
import {$inputRule} from '@milkdown/kit/utils';

// Use the editor's input-rule history; existing/pasted Markdown is untouched.
export const noteArrowRule=$inputRule(()=>new InputRule(/->$/,(state,match,start,end)=>{
 // A multi-character replacement may include an uninserted prefix. Leave
 // those bulk inputs literal rather than constructing an invalid range.
 const cursor=state.selection.$from;
 if(start>end || cursor.parent.type.spec.code || (state.storedMarks??cursor.marks()).some(mark=>mark.type.spec.code))return null;
 return state.tr.insertText('→',start,end);
},{inCodeMark:false}));

const selectedBullet=state=>{
 const selection=state.selection;
 if(!(selection instanceof NodeSelection) || selection.node.type.name!=='list_item')return null;
 return {node:selection.node,pos:selection.from,parent:selection.$from.parent,index:selection.$from.index()};
};
const currentBullet=state=>{
 const {$from}=state.selection;
 for(let depth=$from.depth;depth>0;depth--)if($from.node(depth).type.name==='list_item')return $from.before(depth);
 return null;
};
const editBullet=view=>{
 const block=selectedBullet(view.state);if(!block)return false;
 view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(block.pos+1),1)).scrollIntoView());
 view.focus();return true;
};
const moveBullet=(view,direction)=>{
 const {state}=view,block=selectedBullet(state);if(!block)return false;
 const next=block.index+direction;
 // Consume the shortcut at a boundary without changing the list hierarchy.
 if(next<0 || next>=block.parent.childCount)return true;
 const sibling=block.parent.child(next);
 if(sibling.type!==block.node.type)return true;
 const start=direction<0?block.pos-sibling.nodeSize:block.pos;
 const end=direction<0?block.pos+block.node.nodeSize:block.pos+block.node.nodeSize+sibling.nodeSize;
 const nodes=direction<0?[block.node,sibling]:[sibling,block.node];
 const position=direction<0?start:start+sibling.nodeSize;
 const tr=closeHistory(state.tr).replaceWith(start,end,nodes);
 tr.setSelection(NodeSelection.create(tr.doc,position));
 view.dispatch(tr.scrollIntoView());
 view.dispatch(closeHistory(view.state.tr));
 view.focus();return true;
};
export const handleNoteBlockKey=(event,view)=>{
 if(event.isComposing || view.composing || event.altKey || event.ctrlKey)return false;
 if(event.key==='Escape' && !event.metaKey && !event.shiftKey){
  // Let a visible formatting menu handle its own Escape first.
  if([...document.querySelectorAll('.milkdown-slash-menu')].some(el=>el.getClientRects().length && getComputedStyle(el).visibility!=='hidden'))return false;
  if(selectedBullet(view.state))return editBullet(view);
  const position=currentBullet(view.state);if(position==null)return false;
  view.dispatch(view.state.tr.setSelection(NodeSelection.create(view.state.doc,position)).scrollIntoView());view.focus();return true;
 }
 if(event.key==='Enter' && !event.metaKey && !event.shiftKey)return editBullet(view);
 if(event.metaKey && event.shiftKey && ['ArrowUp','ArrowDown'].includes(event.key))return moveBullet(view,event.key==='ArrowUp'?-1:1);
 return false;
};
