# Copyright (c) 2026 Moritz Mantel
# SPDX-License-Identifier: AGPL-3.0-or-later

VERSION := $(shell sed -n "s/^our \$$VERSION = '\(.*\)';/\1/p" pve-npiv)
DESTDIR ?=
DEB = pve-npiv_$(VERSION)_all.deb

all:
	@echo "make deb        build $(DEB)"
	@echo "make install    install without a package"
	@echo "make uninstall  remove what 'make install' has installed"
	@echo "make check      run the tests that need no privileges"
	@echo "make lint       check the source with shellcheck and perlcritic"

files:
	install -D -m 755 pve-npiv $(DESTDIR)/usr/sbin/pve-npiv
	install -D -m 755 udev/pve-npiv-id $(DESTDIR)/usr/lib/udev/pve-npiv-id
	install -D -m 644 udev/57-pve-npiv.rules $(DESTDIR)/usr/lib/udev/rules.d/57-pve-npiv.rules
	install -D -m 644 pve-npiv.multipath.conf $(DESTDIR)/etc/multipath/conf.d/pve-npiv.conf
	install -d $(DESTDIR)/var/lib/vz/snippets
	ln -sfn /usr/sbin/pve-npiv $(DESTDIR)/var/lib/vz/snippets/pve-npiv

install: files
	sh debian/postinst configure

uninstall:
	sh debian/prerm remove
	rm -f /usr/sbin/pve-npiv /usr/lib/udev/pve-npiv-id \
	  /usr/lib/udev/rules.d/57-pve-npiv.rules \
	  /etc/multipath/conf.d/pve-npiv.conf /var/lib/vz/snippets/pve-npiv
	sh debian/postrm remove

deb:
	rm -rf build
	$(MAKE) files DESTDIR=build
	install -D -m 644 README.md build/usr/share/doc/pve-npiv/README.md
	install -m 644 debian/copyright build/usr/share/doc/pve-npiv/copyright
	install -d build/DEBIAN
	sed 's/@VERSION@/$(VERSION)/' debian/control > build/DEBIAN/control
	install -m 644 debian/conffiles build/DEBIAN/
	install -m 755 debian/postinst debian/prerm debian/postrm build/DEBIAN/
	dpkg-deb --root-owner-group --build build $(DEB)
	rm -rf build

check:
	perl -cw pve-npiv
	sh test/run.sh

lint:
	shellcheck -S warning test/*.sh udev/pve-npiv-id debian/postinst debian/prerm debian/postrm
	perlcritic --severity 4 pve-npiv

clean:
	rm -rf build pve-npiv_*.deb

.PHONY: all files install uninstall deb check lint clean
