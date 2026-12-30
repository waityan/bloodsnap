# 标注模块构建(Linux VM 与 macOS 通用)
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=c11

test_annotate: annotate.c annotate_blood_bridge.c test_annotate.c annotate.h
	$(CC) $(CFLAGS) -o $@ annotate.c annotate_blood_bridge.c test_annotate.c -lm -lz

# macOS: 中文文字 shim 编译检查(无 GUI/TCC)
shim_check:
	clang -O2 -Wall -c annotate_text_shim.m -o /tmp/annotate_text_shim.o \
		-framework CoreText -framework CoreGraphics -framework Foundation

test: test_annotate
	mkdir -p evidence
	./test_annotate evidence

clean:
	rm -f test_annotate
