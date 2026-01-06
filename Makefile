CC      := clang
CFLAGS  := -O2 -Wall -Wextra -Wpedantic
LDFLAGS := -framework Foundation -framework CoreAudio -framework AudioToolbox -lpthread -lm

TARGET  := spkrdump
SRC     := spkrdump.m

APP     := SpkrDump.app
APP_BIN := $(APP)/Contents/MacOS/$(TARGET)
APP_PLIST_SRC := spkrdump-Info.plist
APP_PLIST := $(APP)/Contents/Info.plist

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

clean:
	rm -f $(TARGET)
	rm -rf $(APP)

app: $(TARGET) $(APP_PLIST_SRC)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS
	cp $(TARGET) $(APP_BIN)
	cp $(APP_PLIST_SRC) $(APP_PLIST)
	codesign -s - -f --timestamp=none $(APP)
	codesign -vvv --deep --strict $(APP)

.PHONY: all clean app
