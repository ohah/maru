//! 페이지의 `window.print` 앞뒤에 표시를 보내는 스크립트(인쇄 — `print.zig` 머리 주석). 렌더러가 문서가 생길 때, 페이지 스크립트보다 먼저 돌린다.
//!
//! 원래 함수는 그대로 부른다(그리기가 끝날 때까지 멈추는 것도 그대로) — Proxy 라 이름·`length` 도 같고, 드러나는 차이는 `toString()` 이 이름
//! 없는 네이티브 함수 모양이라는 것이다(알림 대리 스크립트와 같은 값). `send` 는 전역에 두지 않고 인자로 받는다.
//!
//! `size()` 는 그 문서의 `@page { size: … }` 글이다 — 나중 것이 이긴다. 선택자가 있는 `@page :first` 는 보지 않고(한 인쇄에 용지 하나),
//! 화면 전용 매체의 것과 다른 출처의 스타일시트(읽을 수 없다)는 건너뛴다.

const std = @import("std");

const size_part =
    \\function size(){var out='',left=50000;
    \\function on(m){return !m||/(^|,)\s*((only\s+)?(print|all)\b|not\s+screen\b|\(|$)/i.test(m.mediaText)}
    \\function walk(list){for(var i=0;i<list.length&&left-->0;i++){var r=list[i];
    \\if(r.type===6){if(!r.selectorText){var s=r.style.getPropertyValue('size');if(s)out=s}}
    \\else if(r.type===3){if(r.styleSheet&&on(r.media))sheet(r.styleSheet)}
    \\else if(r.type===4){if(on(r.media))walk(r.cssRules)}
    \\else if((r.type===0||r.type===12)&&r.cssRules)walk(r.cssRules)}}
    \\function sheet(s){try{if(!s.disabled&&on(s.media))walk(s.cssRules)}catch(e){}}
    \\try{var a=document.styleSheets,b=document.adoptedStyleSheets||[],i;
    \\for(i=0;i<a.length;i++)sheet(a[i]);for(i=0;i<b.length;i++)sheet(b[i])}catch(e){}
    \\return (''+out).slice(0,64)}
;

/// 문서가 생길 때 — `send(kind, size)`.
pub const wrap = "(function(send){'use strict';var P=window.print,A=Reflect.apply;if(typeof P!=='function')return;" ++ size_part ++
    "window.print=new Proxy(P,{__proto__:null,apply:function(f,self,a){try{send(1,size())}catch(e){}" ++
    "try{return A(f,self,a)}finally{try{send(2,'')}catch(e){}}}})})";

/// 사람이 인쇄를 청했을 때 그 문서의 용지를 묻는다.
pub const ask = "(function(send){'use strict';" ++ size_part ++ "send(3,size())})";

pub const begin = 1;
pub const end = 2;
pub const size_reply = 3;

comptime {
    std.debug.assert(begin == 1 and end == 2 and size_reply == 3); // 위 글 속의 수
}
