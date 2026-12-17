/*
 * net_view.c - 結果以 TCP 傳到電腦，格式見 net_view.h
 */
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "net_view.h"

#define HDR_BYTES 44

static int send_all(int fd, const uint8_t *p, size_t len)
{
	while (len) {
		ssize_t r = send(fd, p, len, MSG_NOSIGNAL);

		if (r < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		p += r;
		len -= (size_t)r;
	}
	return 0;
}

static int connect_to(const struct net_view *n)
{
	struct sockaddr_in a;
	int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;

	if (fd < 0)
		return -1;
	memset(&a, 0, sizeof(a));
	a.sin_family = AF_INET;
	a.sin_port = htons(n->port);
	if (inet_pton(AF_INET, n->host, &a.sin_addr) != 1 ||
	    connect(fd, (struct sockaddr *)&a, sizeof(a)) < 0) {
		close(fd);
		return -1;
	}
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	return fd;
}

static void *sender(void *arg)
{
	struct net_view *n = arg;
	int warned = 0;

	for (;;) {
		pthread_mutex_lock(&n->mu);
		while (!n->pending && !n->quit)
			pthread_cond_wait(&n->cv, &n->mu);
		if (n->quit) {
			pthread_mutex_unlock(&n->mu);
			break;
		}
		n->pending = 0;
		n->sending = 1;
		pthread_mutex_unlock(&n->mu);

		if (n->fd < 0) {
			n->fd = connect_to(n);
			if (n->fd < 0) {
				if (!warned)
					fprintf(stderr, "net view: cannot connect to %s:%d (retrying)\n", n->host, n->port);
				warned = 1;
				sleep(1);
			} else {
				fprintf(stderr, "net view: connected to %s:%d\n", n->host, n->port);
				warned = 0;
			}
		}
		if (n->fd >= 0 && send_all(n->fd, n->buf, n->len) < 0) {
			fprintf(stderr, "net view: connection closed\n");
			close(n->fd);
			n->fd = -1;
		}

		pthread_mutex_lock(&n->mu);
		n->sending = 0;
		pthread_mutex_unlock(&n->mu);
	}
	return NULL;
}

int net_view_open(struct net_view *n, const char *host_port)
{
	const char *c = strrchr(host_port, ':');

	memset(n, 0, sizeof(*n));
	n->fd = -1;
	if (!c || (size_t)(c - host_port) >= sizeof(n->host)) {
		fprintf(stderr, "net view: use host:port, e.g. 192.168.1.10:5002\n");
		return -1;
	}
	memcpy(n->host, host_port, (size_t)(c - host_port));
	n->port = atoi(c + 1);
	pthread_mutex_init(&n->mu, NULL);
	pthread_cond_init(&n->cv, NULL);
	if (pthread_create(&n->th, NULL, sender, n)) {
		perror("net view thread");
		return -1;
	}
	n->started = 1;
	return 0;
}

static void put32(uint8_t *p, uint32_t v)
{
	memcpy(p, &v, 4);                  /* Zynq 為 little-endian */
}

static void putf(uint8_t *p, float v)
{
	memcpy(p, &v, 4);
}

void net_view_post(struct net_view *n, const struct net_frame *f)
{
	size_t npx = (size_t)f->w * f->h, need = HDR_BYTES + npx * (f->checked ? 4 : 3);
	uint8_t *p;

	if (!n->started || pthread_mutex_trylock(&n->mu))
		return;
	if (n->sending || n->pending) {       /* 上一張還沒送完：跳過這張 */
		pthread_mutex_unlock(&n->mu);
		return;
	}
	if (need > n->cap) {
		free(n->buf);
		n->buf = malloc(need);
		n->cap = n->buf ? need : 0;
		if (!n->buf) {
			pthread_mutex_unlock(&n->mu);
			return;
		}
	}
	p = n->buf;
	memcpy(p, "SVF1", 4);
	put32(p + 4, f->w);
	put32(p + 8, f->h);
	put32(p + 12, f->checked ? 1 : 0);
	putf(p + 16, f->z_m);
	putf(p + 20, f->d_px);
	putf(p + 24, f->inlier);
	putf(p + 28, f->lr_keep);
	putf(p + 32, f->fps);
	putf(p + 36, f->hw_ms);
	put32(p + 40, 0);
	p += HDR_BYTES;
	memcpy(p, f->left, npx);
	memcpy(p + npx, f->right, npx);
	memcpy(p + 2 * npx, f->disp, npx);
	if (f->checked)
		memcpy(p + 3 * npx, f->checked, npx);
	n->len = need;
	n->pending = 1;
	pthread_cond_signal(&n->cv);
	pthread_mutex_unlock(&n->mu);
}

void net_view_close(struct net_view *n)
{
	if (!n->started)
		return;
	pthread_mutex_lock(&n->mu);
	n->quit = 1;
	pthread_cond_signal(&n->cv);
	pthread_mutex_unlock(&n->mu);
	pthread_join(n->th, NULL);
	if (n->fd >= 0)
		close(n->fd);
	free(n->buf);
	n->started = 0;
}
