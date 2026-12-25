DEB_HOST_ARCH ?= iphoneos-arm
ifeq ($(DEB_HOST_ARCH),iphoneos-arm)
BOOTSTRAP_PREFIX ?=
MIN_IOS ?= 12.0
else ifeq ($(DEB_HOST_ARCH),iphoneos-arm64)
BOOTSTRAP_PREFIX ?= /var/jb
MIN_IOS ?= 15.0
else
$(error Set DEB_HOST_ARCH to iphoneos-arm or iphoneos-arm64)
endif

export IOS_COMPAT_LINK = native
CC ?= clang
INSTALL ?= install
CFLAGS ?= -O2
# The Remorix compiler driver already supplies both -target and -isysroot.
ifndef IOS_TARGET_TRIPLE
TARGET_FLAGS ?= -target arm64-apple-ios$(MIN_IOS) $(if $(SDKROOT),-isysroot $(SDKROOT))
endif
DPKG_BINDIR ?= $(BOOTSTRAP_PREFIX)/usr/bin
DPKG_CONFIGDIR ?= $(BOOTSTRAP_PREFIX)/etc/dpkg
libexecdir ?= $(BOOTSTRAP_PREFIX)/usr/libexec
mandir ?= $(BOOTSTRAP_PREFIX)/usr/share/man
BUILD_DIR ?= build/$(DEB_HOST_ARCH)
program = $(BUILD_DIR)/remorix-firmware
hook = $(BUILD_DIR)/divert
docdir = $(BOOTSTRAP_PREFIX)/usr/share/doc/remorix-firmware
sources = src/main.m src/Discovery.m src/Metadata.m src/Archive.m src/Database.m \
          src/Version.m src/Target.m src/Plan.m src/Cydia.m
defines = -DPACKAGE_ARCH='"$(DEB_HOST_ARCH)"' -DBOOTSTRAP_PREFIX='"$(BOOTSTRAP_PREFIX)"' \
          -DDPKG_BINDIR='"$(DPKG_BINDIR)"' -DDPKG_CONFIGDIR='"$(DPKG_CONFIGDIR)"'

.PHONY: all install stage-deb clean
all: $(program)

$(program): $(sources) src/Firmware.h src/GestaltKeys.h Makefile
	mkdir -p "$(BUILD_DIR)"
	$(CC) $(TARGET_FLAGS) $(CPPFLAGS) $(defines) $(CFLAGS) $(OBJCFLAGS) -fobjc-arc \
	    $(sources) $(LDFLAGS) -framework Foundation -framework CoreFoundation $(LDLIBS) -o "$@"

$(hook): packaging/divert.c Makefile
	mkdir -p "$(BUILD_DIR)"
	$(CC) $(TARGET_FLAGS) $(CPPFLAGS) $(defines) $(CFLAGS) $< $(LDFLAGS) $(LDLIBS) -o "$@"

define stage_command
	$(INSTALL) -d "$(DESTDIR)$(libexecdir)" "$(DESTDIR)$(mandir)/man8"
	$(INSTALL) -m 0755 "$(program)" "$(DESTDIR)$(libexecdir)/remorix-firmware"
	$(INSTALL) -m 0644 remorix-firmware.8 "$(DESTDIR)$(mandir)/man8/remorix-firmware.8"
endef

install: $(program) remorix-firmware.8
	$(stage_command)

# Only the package may install the shared entry points, after its preinst.
stage-deb: $(program) $(hook) remorix-firmware.8 packaging/control.in README.md COPYING
	@test -n "$(VERSION)" && test "$(abspath $(DESTDIR))" = "$(DESTDIR)" && test ! -e "$(DESTDIR)" && test ! -L "$(DESTDIR)" || \
	    { echo 'Set VERSION and a new absolute DESTDIR for stage-deb.' >&2; exit 1; }
	@test "$(libexecdir)" = "$(BOOTSTRAP_PREFIX)/usr/libexec" || \
	    { echo 'The package entry points require the default libexecdir.' >&2; exit 1; }
	mkdir "$(DESTDIR)"
	$(stage_command)
	$(INSTALL) -d "$(DESTDIR)/DEBIAN" "$(DESTDIR)$(libexecdir)/cydia" "$(DESTDIR)$(docdir)"
	$(INSTALL) -m 0644 README.md COPYING "$(DESTDIR)$(docdir)/"
	ln -s remorix-firmware "$(DESTDIR)$(libexecdir)/firmware"
	ln -s remorix-firmware "$(DESTDIR)$(libexecdir)/firmware.sh"
	sed -e 's/@ARCH@/$(DEB_HOST_ARCH)/' -e 's/@VERSION@/$(VERSION)/' packaging/control.in >"$(DESTDIR)/DEBIAN/control"
	printf 'interest-noawait %s\n' "$(libexecdir)/firmware" "$(libexecdir)/firmware.sh" \
	    "$(libexecdir)/cydia/firmware.sh" >"$(DESTDIR)/DEBIAN/triggers"
	$(INSTALL) -m 0755 "$(hook)" "$(DESTDIR)/DEBIAN/preinst"
	$(INSTALL) -m 0755 "$(hook)" "$(DESTDIR)/DEBIAN/postinst"
	$(INSTALL) -m 0755 "$(hook)" "$(DESTDIR)/DEBIAN/postrm"

clean:
	rm -f "$(program)" "$(hook)"
