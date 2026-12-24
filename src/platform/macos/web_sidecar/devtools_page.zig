//! DevTools 화면(`devtools://devtools/bundled/devtools_app.html`)과 sidecar 를 잇는 스크립트(`devtools_ui.zig`). 렌더러가 그 문서가 생길 때, 화면의
//! 스크립트보다 먼저 돌린다.
//!
//! 화면은 `DevToolsHost.sendMessageToEmbedder(JSON)` 으로 자기를 띄운 쪽에 말한다. Chromium 은 이 문서에 제 `DevToolsHost` 를 이미 넣어 준다(설정
//! 저장·기능 목록·소스맵 받기를 한다 — 실측 CEF 154) — 그것은 그대로 쓰고(`N` 의 것만), 페이지의 CDP 와 창에 관한 것만 가로챈다. Chromium 은 우리
//! 스크립트보다 **뒤에** 그 전역을 쓰므로 접근자로 받아 둔다. 새 창을 여는 원래 길(`openInNewTab` 등)로는 하나도 보내지 않는다.
//!
//! 「별도 창으로 분리」하면 화면이 둘째 창(`frame_url` — 틀)을 연다. 휴대폰 화면의 크기 도구가 그리로 옮겨 가고, 페이지 자리도 틀 안의 자리로 온다
//! (Chrome 은 그 창을 페이지 탭 밑에 깐다 — sidecar 가 이어 받아 maru 가 깐다). 붙이고 떼는 순간의 옛 자리는 뜻이 없어 0 으로 비운다 — 화면이 곧 새로 잰다.
//!
//! 확대·축소하는 사이 화면은 옛 배율로 잰 자리를 잠깐 알린다 — 그대로 전하면 페이지가 한 순간 작아졌다 돌아온다(실측 22 ms). 그 직후의 자리는 가라앉은 뒤 한 번만
//! 전한다.
//!
//! 화면이 답을 기다리는 말(`id`)에는 모두 답한다 — 답이 없으면 화면이 그 자리에서 멈춘다.

pub const protocol = 1;
pub const dock = 2;
pub const close = 3;
pub const open_tab = 4;
pub const copy = 5;
pub const ready = 6;
pub const hello = 7;
pub const raise = 8;
pub const zoom = 9;

pub const url = "devtools://devtools/bundled/devtools_app.html?can_dock=true";
/// DevTools 탭이 갈 수 있는 곳(주 프레임) — 화면의 「다시 불러오기」도 이 안이다.
pub const url_prefix = "devtools://devtools/bundled/";
/// 분리한 화면이 여는 틀(`window.open`).
pub const frame_url = "devtools://devtools/bundled/device_mode_emulation_frame.html";

/// `(send)` — `send(종류, 글)`.
pub const script =
    \\(function(send){'use strict';
    \\if(location.protocol!=='devtools:'||window.top!==window)return;
    \\var native=null,docked=true,rect=[0,0,0,0],files={},zoomed=-1e9,settle=0;
    \\var N={loadCompleted:1,getPreferences:1,getPreference:1,setPreference:1,removePreference:1,clearPreferences:1,registerPreference:1,getSyncInformation:1,getHostConfig:1,loadNetworkResource:1};
    \\function soon(f){Promise.resolve().then(f)}
    \\function dock(){send(2,[docked?1:0].concat(rect).join(','))}
    \\function flush(u){var f=files[u],a=document.createElement('a'),o=URL.createObjectURL(new Blob(f.parts));delete files[u];
    \\a.href=o;a.download=(u.split(/[?#]/)[0].split('/').pop()||'devtools').slice(0,120);a.click();setTimeout(function(){URL.revokeObjectURL(o)},60000)}
    \\function later(u){clearTimeout(files[u].timer);files[u].timer=setTimeout(flush,700,u)}
    \\function run(o,m){var p=o.params||[],u=p[0];
    \\if(N[o.method]&&native){native.sendMessageToEmbedder(m);if(o.method==='loadCompleted')soon(function(){InspectorFrontendAPI.setUseSoftMenu(true)});return}
    \\switch(o.method){
    \\case 'dispatchProtocolMessage':send(1,u);return;
    \\case 'setIsDocked':docked=!!u;rect=[0,0,0,0];dock();break;
    \\case 'setInspectedPageBounds':rect=[u.x,u.y,u.width,u.height].map(Math.round);clearTimeout(settle);if(performance.now()-zoomed<500)settle=setTimeout(dock,80);else dock();break;
    \\case 'closeWindow':send(3,'');break;
    \\case 'bringToFront':send(8,'');break;
    \\case 'zoomIn':case 'zoomOut':case 'resetZoom':zoomed=performance.now();send(9,o.method);break;
    \\case 'openInNewTab':send(4,String(u));break;
    \\case 'readyForTest':send(6,'');break;
    \\case 'requestFileSystems':soon(function(){DevToolsAPI.fileSystemsLoaded([])});break;
    \\case 'save':files[u]={parts:[p[3]?Uint8Array.from(atob(p[1]),function(c){return c.charCodeAt(0)}):p[1]],timer:0};later(u);soon(function(){DevToolsAPI.savedURL(u)});break;
    \\case 'append':if(files[u]){files[u].parts.push(p[1]);later(u);soon(function(){DevToolsAPI.appendedToURL(u)})}break;
    \\}
    \\if(o.id)soon(function(){DevToolsAPI.embedderMessageAck(o.id,null)})}
    \\var host={sendMessageToEmbedder:function(m){run(JSON.parse(m),m)},platform:function(){return 'mac'},zoomFactor:function(){return native?native.zoomFactor():1},
    \\isHostedMode:function(){return false},copyText:function(t){send(5,String(t))},showContextMenuAtPoint:function(){},
    \\isolatedFileSystem:function(){return null},upgradeDraggedFileSystemPermissions:function(){}};
    \\Object.defineProperty(window,'DevToolsHost',{get:function(){return host},set:function(v){native=v}});
    \\send(7,'')})
;

comptime {
    const assert = @import("std").debug.assert;
    assert(protocol == 1 and dock == 2 and close == 3 and open_tab == 4 and copy == 5 and ready == 6 and hello == 7 and raise == 8 and zoom == 9); // 위 글 속의 수
}
