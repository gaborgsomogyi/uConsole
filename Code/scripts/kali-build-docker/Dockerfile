# Build environment for ../kali-build-cm4.sh. The script itself is not
# baked in: the wrappers mount the repo's copy at /src, so editing it needs
# no image rebuild. The entrypoint strips CRs first, because a Windows
# checkout may hand it over with CRLF line endings, which bash rejects.
FROM debian:trixie-slim

RUN apt-get update \
	&& apt-get install -y --no-install-recommends \
		ca-certificates \
		coreutils \
		curl \
		e2fsprogs \
		fdisk \
		mount \
		pbzip2 \
		python3 \
		util-linux \
		xz-utils \
	&& rm -rf /var/lib/apt/lists/*

WORKDIR /work

ENTRYPOINT ["/bin/sh", "-c", "tr -d '\\r' < /src/kali-build-cm4.sh > /usr/local/bin/kali-build-cm4.sh && exec bash /usr/local/bin/kali-build-cm4.sh \"$@\"", "kali-build-cm4.sh"]
