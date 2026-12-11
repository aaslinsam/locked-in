// Locked In ranks: score = minutes locked in (30 per finished session). 1 is the lowest level of each metal, 3 the highest.
(function(){
  // [metal, level, hours needed]
  var T=[['Bronze',1,0],['Bronze',2,2],['Bronze',3,5],['Silver',1,10],['Silver',2,20],['Silver',3,35],
         ['Gold',1,50],['Gold',2,75],['Gold',3,100],['Diamond',1,150],['Diamond',2,225],['Diamond',3,300],['God',1,9999]];
  var COL={Bronze:'#CD7F32',Silver:'#B8C2CF',Gold:'#F2C14E',Diamond:'#6FD3F7',God:'#A970FF',Cutie:'#FF5FA2'};
  var SPECIAL={cutie:'Cutie 🥰'};
  function tierOf(min,special){min=Math.max(0,min||0);
    if(SPECIAL[special])return{idx:T.length,metal:'Cutie',level:1,name:SPECIAL[special],color:COL.Cutie,min:min,next:null,pct:100};var h=min/60,i=0;for(var k=0;k<T.length;k++)if(h>=T[k][2])i=k;
    var t=T[i],n=T[i+1],from=t[2]*60;if(n&&n[0]==='God')n=null;// God is not a goal to show anyone
    return{idx:i,metal:t[0],level:t[1],name:t[0]==='God'?'God':t[0]+' '+t[1],color:COL[t[0]],min:min,
      next:n?{name:n[0]+' '+n[1],at:n[2]*60}:null,pct:n?Math.min(100,(min-from)/(n[2]*60-from)*100):100}}
  function badge(t,size){var c=t.color,s=size||64,pips='';
    for(var i=0;i<(t.metal==='God'||t.metal==='Cutie'?0:t.level);i++)pips+='<circle cx="'+(32+(i-(t.level-1)/2)*11)+'" cy="44" r="3.6" fill="#fff" opacity=".95"/>';
    var gem=t.metal==='Cutie'?'<path d="M32 45c-9-6-14-11-14-17a6.5 6.5 0 0 1 14-3 6.5 6.5 0 0 1 14 3c0 6-5 11-14 17z" fill="#fff"/><path d="M46 14l1.2 2.8 2.8 1.2-2.8 1.2L46 22l-1.2-2.8-2.8-1.2 2.8-1.2z" fill="#FFE36E"/>':t.metal==='God'?'<path d="M18 40l-2-18 9 8 7-12 7 12 9-8-2 18z" fill="#FFD54A"/><circle cx="32" cy="34" r="3" fill="#fff"/>':t.metal==='Diamond'?'<path d="M24 22h16l5 6-13 12-13-12z" fill="#fff" opacity=".9"/><path d="M19 28h26M28 22l4 18 4-18" stroke="'+c+'" stroke-width="1.4" fill="none"/>'
      :'<path d="M32 17l3.6 7.3 8 1.2-5.8 5.6 1.4 8-7.2-3.8-7.2 3.8 1.4-8-5.8-5.6 8-1.2z" fill="#fff" opacity=".92"/>';
    return '<svg width="'+s+'" height="'+s+'" viewBox="0 0 64 64" role="img" aria-label="'+t.name+'"><path d="M32 3l25 9v18c0 16-11 27-25 31C18 57 7 46 7 30V12z" fill="'+c+'"/><path d="M32 3l25 9v18c0 16-11 27-25 31z" fill="#000" opacity=".12"/><path d="M32 8l20 7v15c0 13-9 22-20 26" fill="none" stroke="#fff" stroke-opacity=".35" stroke-width="2"/>'+gem+pips+'</svg>'}
  function hours(min){var h=min/60;return (h<10?h.toFixed(1):Math.round(h))+' h'}
  window.Rank={tiers:T,colors:COL,tierOf:tierOf,badge:badge,hours:hours};
  // self-check
  console.assert(tierOf(0).name==='Bronze 1'&&tierOf(119).name==='Bronze 1'&&tierOf(120).name==='Bronze 2'&&tierOf(600).name==='Silver 1'&&tierOf(18000).name==='Diamond 3'&&tierOf(18000).next===null&&Math.round(tierOf(60).pct)===50&&tierOf(599940).name==='God'&&tierOf(60,'cutie').metal==='Cutie'&&tierOf(60,'nope').name==='Bronze 1'&&tierOf(599940).next===null,'rank self-check');
})();
