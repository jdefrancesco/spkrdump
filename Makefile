CC      := clang
CFLAGS  := -O2 -Wall -Wextra -Wpedantic
LDFLAGS := -framework Foundation -framework CoreAudio -framework AudioToolbox -lpthread -lm

TARGET  := sysrec
SRC     := sysrec.m

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

clean:
	rm -f $(TARGET)

.PHONY: all clean
