# Build the bootc images locally or in CI.
#   make                       # build all images for FEDORA_VERSION
#   make k3s-server FEDORA_VERSION=44
#   make push                  # push all images (all tags)
#   make qcow2 IMAGE=k3s-server  # build output/fedora-bootc-k3s-server-<ver>.qcow2
#   make qcow2 COMPRESS=1        # same, zstd-compressed inside the qcow2 (needs qemu-img)
FEDORA_VERSION ?= 45
# renovate: datasource=github-releases depName=k3s-io/k3s
K3S_VERSION    ?= v1.37.2+k3s1
REGISTRY       ?= ghcr.io/spktra
DATE           ?= $(shell date +%Y%m%d)
PODMAN         ?= podman

# qcow2 settings
IMAGE  ?= base
ROOTFS ?= xfs
OUTPUT ?= output
CONFIG ?=
COMPRESS ?=
SUDO   ?= sudo
BIB    ?= quay.io/centos-bootc/bootc-image-builder:latest

PREFIX := $(REGISTRY)/fedora-bootc
IMAGES := base podman k3s-server k3s-agent
BASE   := $(PREFIX)-base:$(FEDORA_VERSION)

# Tags: <fedora> and <fedora>-<date> for every image, plus <fedora>-<k3s version> for the k3s
# images. '+' is not allowed in tags, so v1.37.2+k3s1 becomes v1.37.2-k3s1.
K3S_TAG  := $(subst +,-,$(K3S_VERSION))
tag_list  = $(FEDORA_VERSION) $(FEDORA_VERSION)-$(DATE) \
            $(if $(filter k3s-%,$(1)),$(FEDORA_VERSION)-$(K3S_TAG))
tags      = $(foreach t,$(call tag_list,$(1)),-t $(PREFIX)-$(1):$(t))

BUILD = $(PODMAN) build --build-arg FEDORA_VERSION=$(FEDORA_VERSION)

.PHONY: all $(IMAGES) push qcow2
all: $(IMAGES)

base:
	$(BUILD) --pull=newer $(call tags,base) base

podman: base
	$(BUILD) --build-arg BASE_IMAGE=$(BASE) $(call tags,$@) podman

k3s-server k3s-agent: base
	$(BUILD) --build-arg BASE_IMAGE=$(BASE) --build-arg K3S_VERSION=$(K3S_VERSION) \
		--target $@ $(call tags,$@) k3s

push:
	$(foreach image,$(IMAGES),$(foreach t,$(call tag_list,$(image)),\
		$(PODMAN) push $(PREFIX)-$(image):$(t) &&)) true

# Images are built and pulled with rootless podman. bootc-image-builder itself must run rootful
# (it needs loop devices and mounts), so the image is copied from the rootless storage into root's
# storage right before the build, and only that step uses $(SUDO).
QCOW2_REF  = $(PREFIX)-$(IMAGE):$(FEDORA_VERSION)
QCOW2_WORK = $(OUTPUT)/.bib-$(IMAGE)-$(FEDORA_VERSION)
QCOW2_FILE = $(OUTPUT)/fedora-bootc-$(IMAGE)-$(FEDORA_VERSION).qcow2
qcow2:
	rm -rf $(QCOW2_WORK) && mkdir -p $(QCOW2_WORK)
	$(PODMAN) image exists $(QCOW2_REF) || $(PODMAN) pull $(QCOW2_REF)
	$(PODMAN) save $(QCOW2_REF) | $(SUDO) $(PODMAN) load
	$(SUDO) $(PODMAN) run --rm --privileged --pull=newer \
		--security-opt label=type:unconfined_t \
		-v $(abspath $(QCOW2_WORK)):/output \
		-v /var/lib/containers/storage:/var/lib/containers/storage \
		$(if $(CONFIG),-v $(abspath $(CONFIG)):/config.toml:ro) \
		$(BIB) --type qcow2 --rootfs $(ROOTFS) --chown $(shell id -u):$(shell id -g) \
		$(QCOW2_REF)
ifneq ($(COMPRESS),)
	qemu-img convert -p -c -O qcow2 -o compression_type=zstd $(QCOW2_WORK)/qcow2/disk.qcow2 $(QCOW2_FILE)
else
	mv $(QCOW2_WORK)/qcow2/disk.qcow2 $(QCOW2_FILE)
endif
	rm -rf $(QCOW2_WORK)
