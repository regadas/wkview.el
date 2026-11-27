EMACS_INCLUDE ?= $(if $(wildcard /opt/homebrew/include/emacs-module.h),/opt/homebrew/include,/usr/local/include)
CC ?= clang
CFLAGS ?= -O2 -Wall -Wextra -fPIC -fobjc-arc -I$(EMACS_INCLUDE)
LDFLAGS ?= -shared -framework Cocoa -framework WebKit

TARGET = wkview-module.dylib
SRC = wkview-module.m

.PHONY: all clean

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) $(SRC) -o $(TARGET) $(LDFLAGS)

clean:
	rm -f $(TARGET)
