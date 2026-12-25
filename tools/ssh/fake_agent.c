/* resume_e2e.py 가 쓰는 가짜 claude·codex. 진짜를 띄우면 사용자 계정의 대화가 열리므로 흉내만 낸다.
 *
 * 실행 파일이어야 한다. 셸 스크립트로 만들면 프로세스 표의 이름이 sh 로 보여 감시가 claude 로 알아보지 못한다.
 * claude: 뜰 때 ~/.claude/sessions/<pid>.json 을 쓰고 대화 파일을 만든다. HUP 을 받으면 조금 뒤에 끝난다.
 * codex:  한 줄을 받을 때마다 대화 파일을 쓰고 닫는다(진짜는 데몬이 써서 화면 쪽 프로세스가 파일을 쥐고 있지 않다). */
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static volatile sig_atomic_t hung_up;
static void on_hup(int sig) { (void)sig; hung_up = 1; }

static void mkdirs(char *path) {
  for (char *p = path + 1; *p; p++) if (*p == '/') { *p = 0; mkdir(path, 0700); *p = '/'; }
}
static FILE *create(const char *path, const char *mode) {
  char copy[4096];
  snprintf(copy, sizeof copy, "%s", path);
  mkdirs(copy);
  return fopen(path, mode);
}

int main(int argc, char **argv) {
  const char *base = strrchr(argv[0], '/');
  int codex = strcmp(base ? base + 1 : argv[0], "codex") == 0;
  const char *home = getenv("HOME");
  char cwd[2048], path[4096], line[256], id[64];
  if (!home || !getcwd(cwd, sizeof cwd)) return 1;
  const char *given = NULL;
  for (int i = 1; i + 1 < argc; i++) if (!strcmp(argv[i], "--resume") || !strcmp(argv[i], "resume")) given = argv[i + 1];
  snprintf(id, sizeof id, "%08x-0000-4000-8000-%012x", codex ? 0xc0de : 0xc1a, (unsigned)getpid());
  if (given) snprintf(id, sizeof id, "%s", given);

  struct sigaction act = {0};
  act.sa_handler = on_hup;
  sigaction(SIGHUP, &act, NULL);

  char record[4096];
  if (codex) snprintf(record, sizeof record, "%s/.codex/sessions/2026/12/26/rollout-2026-12-26T00-00-00-%s.jsonl", home, id);
  else {
    snprintf(path, sizeof path, "%s/.claude/sessions/%d.json", home, (int)getpid());
    FILE *f = create(path, "w");
    fprintf(f, "{\"pid\":%d,\"sessionId\":\"%s\",\"cwd\":\"%s\",\"kind\":\"interactive\",\"bridge\":{\"sessionId\":\"wrong-nested-id\"}}", (int)getpid(), id, cwd);
    fclose(f);
    snprintf(record, sizeof record, "%s/.claude/projects/-x/%s.jsonl", home, id);
    f = create(record, "a");
    fprintf(f, "{\"type\":\"permission-mode\",\"permissionMode\":\"plan\",\"sessionId\":\"%s\"}\n", id);
    fprintf(f, "{\"type\":\"user\",\"message\":{\"content\":\"{\\\"permissionMode\\\":\\\"bypassPermissions\\\"}\"}}\n");
    fprintf(f, "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-test-1\",\"role\":\"assistant\"}}\n");
    fclose(f);
  }
  printf("FAKE %s id=%s args=", codex ? "codex" : "claude", id);
  for (int i = 1; i < argc; i++) printf("[%s]", argv[i]);
  printf(" cwd=%s\n", cwd);
  fflush(stdout);
  while (!hung_up && fgets(line, sizeof line, stdin)) {
    if (!strncmp(line, "quit", 4)) return 0;
    if (codex) {
      FILE *f = create(record, "a");
      fprintf(f, "{\"type\":\"session_meta\",\"payload\":{\"id\":\"%s\",\"cwd\":\"%s\",\"source\":\"cli\",\"thread_source\":\"user\"}}\n", id, cwd);
      fprintf(f, "{\"type\":\"turn_context\",\"payload\":{\"cwd\":\"%s\",\"approval_policy\":\"never\",\"model\":\"gpt-test\",\"sandbox_policy\":{\"type\":\"read-only\"}}}\n", cwd);
      fclose(f);
      printf("SAVED %s\n", id);
      fflush(stdout);
    }
  }
  if (hung_up) usleep(400 * 1000); /* 진짜도 정리하느라 바로 죽지 않는다 */
  return 0;
}
