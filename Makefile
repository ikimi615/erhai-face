BUILD_DIR := build
SWIFT_SOURCES := $(wildcard Sources/erhai-face/*.swift)
ORT_OBJ := $(BUILD_DIR)/ort_shim.o

VENDOR_ORT := $(abspath vendor/onnxruntime)
BREW_ORT := /opt/homebrew/opt/onnxruntime

ifneq ($(wildcard $(VENDOR_ORT)/lib/libonnxruntime.dylib),)
  ORT_INC_FLAGS := -I$(VENDOR_ORT)/include
  ORT_LIB := $(VENDOR_ORT)/lib
else
  ORT_INC_FLAGS := -I$(BREW_ORT)/include/onnxruntime -I$(BREW_ORT)/include
  ORT_LIB := $(BREW_ORT)/lib
endif

BUNDLED_ORT_LIB := /usr/local/lib/erhai-face
BIN := $(BUILD_DIR)/erhai-face
PAM_SO := $(BUILD_DIR)/pam_erhaiface.so

CERT_NAME := Erhai Face Local Signer
DETECTED_CERT := $(shell security find-identity -v -p codesigning 2>/dev/null | grep -F "$(CERT_NAME)" | head -n1 | awk '{print $$2}')
CODESIGN_ID ?= $(if $(DETECTED_CERT),$(DETECTED_CERT),-)

FRAMEWORKS := -framework Foundation -framework AppKit -framework SwiftUI -framework AVFoundation -framework Vision -framework CoreML -framework CoreGraphics -framework CoreImage -framework CoreVideo -framework ImageIO -framework Accelerate -framework Security -framework ApplicationServices -framework IOKit

.PHONY: all clean setup-codesign download-ort download-models download-models-apache install-all install-sudo uninstall-sudo install-daemon uninstall-daemon uninstall

all: $(BIN) $(PAM_SO)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(ORT_OBJ): Sources/erhai-face/ort_shim.c Sources/erhai-face/ort_shim.h | $(BUILD_DIR)
	clang -O2 -Wall -Wextra -arch arm64 $(ORT_INC_FLAGS) -c Sources/erhai-face/ort_shim.c -o $(ORT_OBJ)

$(BIN): $(SWIFT_SOURCES) $(ORT_OBJ) Sources/erhai-face/ort_shim.h Info.plist Entitlements.plist | $(BUILD_DIR)
	swiftc -O -target arm64-apple-macosx15.0 \
		-import-objc-header Sources/erhai-face/ort_shim.h \
		$(SWIFT_SOURCES) $(ORT_OBJ) $(FRAMEWORKS) \
		-L$(ORT_LIB) -lonnxruntime \
		-Xlinker -rpath -Xlinker $(BUNDLED_ORT_LIB) \
		-Xlinker -rpath -Xlinker $(ORT_LIB) \
		-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist \
		-o $(BIN)
	codesign --force --options runtime --entitlements Entitlements.plist --sign "$(CODESIGN_ID)" --identifier com.erhai.face-unlock $(BIN)

$(PAM_SO): pam/pam_erhaiface.c | $(BUILD_DIR)
	clang -O2 -Wall -Wextra -arch arm64 -dynamiclib -install_name /usr/local/lib/pam/pam_erhaiface.so -lpam pam/pam_erhaiface.c -o $(PAM_SO)

setup-codesign:
	bash scripts/setup-codesign.sh

download-ort:
	bash scripts/download-onnxruntime.sh

download-models:
	bash scripts/download-models.sh

download-models-apache:
	bash scripts/download-models.sh --apache-only

install-all:
	bash scripts/install-tablet.sh

install-sudo: all
	bash scripts/install-sudo.sh

uninstall-sudo:
	bash scripts/uninstall-sudo.sh

install-daemon: $(BIN)
	bash scripts/install-daemon.sh

uninstall-daemon:
	bash scripts/uninstall-daemon.sh

uninstall:
	bash scripts/uninstall-all.sh

clean:
	rm -rf $(BUILD_DIR)
