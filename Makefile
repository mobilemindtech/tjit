# Makefile -- tjit
#
#   make                build the MIR backend (native/), lib/libjtmir.*
#   make test           run the test suites
#   make install        install the package (PKGDIR, DESTDIR)
#   make uninstall
#   make dist           source archive of HEAD, tjit-VERSION.tar.gz
#
# Variables: TCLSH (the Tcl to build for, default tclsh9.0), PKGDIR (default:
# a directory tjit<version> on that Tcl's auto_path, under its libdir),
# DESTDIR (staging root for packagers).

TCLSH   ?= tclsh9.0
VERSION := $(shell sed -n 's/^package provide tjit //p' lib/tjit.tcl)
PKGDIR  ?= $(shell $(TCLSH) tools/pkgdir.tcl $(VERSION))
FILES    = lib/pkgIndex.tcl lib/tjit.tcl lib/signature.tcl lib/frontend.tcl \
           lib/analyze.tcl lib/codegen.tcl lib/ffi.tcl lib/record.tcl lib/rt.h lib/rt_tcl.h

all:
	$(MAKE) -C native TCLSH="$(TCLSH)"

test: all
	$(TCLSH) tests/all.tcl

install: all
	mkdir -p "$(DESTDIR)$(PKGDIR)"
	cp $(FILES) lib/libjtmir.* "$(DESTDIR)$(PKGDIR)/"
	@echo "installed tjit $(VERSION) in $(DESTDIR)$(PKGDIR)"

uninstall:
	rm -rf "$(DESTDIR)$(PKGDIR)"

dist:
	git archive --format=tar.gz --prefix=tjit-$(VERSION)/ -o tjit-$(VERSION).tar.gz HEAD

clean:
	$(MAKE) -C native clean

.PHONY: all test install uninstall dist clean
