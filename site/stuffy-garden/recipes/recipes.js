document.querySelector('#print').hidden=false;
document.querySelector('#print').onclick=()=>window.print();
const q=s=>document.querySelector(s), steps=[...document.querySelectorAll('article')], boxes=[...document.querySelectorAll('input')];
let i=0;
function count(){q('#count').textContent=boxes.filter(x=>x.checked).length+' of '+boxes.length+' found'}
q('#list').onchange=count;count();q('#controls').hidden=false;
function show(n){
 i=n;q('#next').hidden=false;const guided=n>=0;
 q('#steps').classList.toggle('guided',guided);
 steps.forEach((s,k)=>s.classList.toggle('current',k===n));
 q('#counter').textContent='Step '+(n+1)+' of '+steps.length;
 q('progress').max=steps.length;q('progress').value=n+1;
 q('#meter').hidden=!guided;q('footer').hidden=!guided;
 q('#back').disabled=n===0;q('#next').textContent=n===steps.length-1?'Finish ★':'Next →';
 q('#done').hidden=true;q('#steps').focus();q('#steps').scrollIntoView()
}
q('#start').onclick=()=>show(0);q('#back').onclick=()=>show(i-1);q('#all').onclick=()=>show(-1);
q('#next').onclick=()=>{if(i<steps.length-1)show(i+1);else{q('#done').hidden=false;q('#done').scrollIntoView();q('#next').hidden=true}};
