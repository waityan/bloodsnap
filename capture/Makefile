# 截图外壳模块构建。纯逻辑测试 VM/Mac 均可;shim/harness 仅 macOS。
CC ?= cc
CFLAGS := -std=c11 -Wall -Wextra -O2 -Iinclude
PURE_SRC := src/bs_geometry.c src/bs_hotkeys.c src/bs_i18n.c
# bs_hotkeys.c 系统实表扫描走 CopySymbolicHotKeys(macOS Carbon);
# 非 macOS 时该段编译为空、手表兜底,纯逻辑测试照跑。
ifeq ($(shell uname),Darwin)
# 弱符号 bs_app_log 在可执行文件里缺席须 -U 放行(判空退 stderr)
TEST_LDFLAGS := -framework Carbon -Wl,-U,_bs_app_log
endif

test: tests/test_capture.c $(PURE_SRC) include/bs_capture.h
	$(CC) $(CFLAGS) -o /tmp/test_capture tests/test_capture.c $(PURE_SRC) -lm $(TEST_LDFLAGS)
	/tmp/test_capture

# macOS:静态库(集成岗链接)+ harness
libbs_capture.a: src/bs_shim.m $(PURE_SRC) include/bs_capture.h
	clang -fobjc-arc -mmacosx-version-min=15.0 -O2 -Iinclude \
		-c src/bs_shim.m -o /tmp/bs_shim.o
	clang $(CFLAGS) -mmacosx-version-min=15.0 -c src/bs_geometry.c -o /tmp/bs_geometry.o
	clang $(CFLAGS) -mmacosx-version-min=15.0 -c src/bs_hotkeys.c -o /tmp/bs_hotkeys.o
	ar rcs $@ /tmp/bs_shim.o /tmp/bs_geometry.o /tmp/bs_hotkeys.o

bs_harness: src/bs_harness.m libbs_capture.a
	clang -fobjc-arc -mmacosx-version-min=15.0 -O2 -Iinclude \
		src/bs_harness.m libbs_capture.a \
		-framework AppKit -framework Carbon -framework ScreenCaptureKit \
		-o $@

mac-check: libbs_capture.a bs_harness test
	./bs_harness defaults
	./bs_harness config
	./bs_harness register
	ls -l libbs_capture.a bs_harness
