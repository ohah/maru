//! 작업 기능(응용 계층). 규칙은 docs/layering-and-portability.md §2.1, 옮기는 순서는 docs/plans/hexagonal-architecture.md HX1.
//! 시험은 `src/app.zig` 의 test 블록이 모은다 — 여기 이름 없는 test 를 두면 필터로 고른 시험마다 하나씩 딸려 가 개수 고정값이 어긋난다.
pub const json_store = @import("task/json_store.zig");
pub const schedule = @import("task/schedule.zig");
