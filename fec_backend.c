#include "config.h"

#ifdef BB_FEATURE_UDPCAST_FEC

#include <stdlib.h>
#include <string.h>

#include "fec_backend.h"
#include "fec.h"
#include "log.h"
#include "udpcast.h"

#ifdef HAVE_LIBERASURECODE
#include <liberasurecode/erasurecode.h>
#include <liberasurecode/erasurecode_backend.h>
#endif

static int current_backend = FEC_BACKEND_BUILTIN;

#ifdef HAVE_LIBERASURECODE
static int lc_desc = -1;
static int lc_k = 0;
static int lc_m = 0;
static int lc_w = 8;
static int lc_hd = 0;

static void lc_reset(void) {
    if (lc_desc >= 0) {
        liberasurecode_instance_destroy(lc_desc);
    }
    lc_desc = -1;
    lc_k = 0;
    lc_m = 0;
}

static void lc_ensure_instance(const struct net_config *config, int k, int m) {
    struct ec_args args;

    if (lc_desc >= 0 && lc_k == k && lc_m == m)
        return;

    lc_reset();

    memset(&args, 0, sizeof(args));
    args.k = k;
    args.m = m;
    args.w = lc_w;
    args.hd = lc_hd;
    args.ct = CHKSUM_NONE;
    lc_desc = liberasurecode_instance_create(EC_BACKEND_JERASURE_RS_VAND, &args);
    if (lc_desc < 0)
        lc_desc = liberasurecode_instance_create(EC_BACKEND_JERASURE_RS_CAUCHY,
                                                 &args);
    if (lc_desc < 0) {
        (void)config;
        udpc_fatal(1, "liberasurecode: instance create failed for k=%d m=%d\n",
                   k, m);
    }

    lc_k = k;
    lc_m = m;
}
#endif

int udpc_fec_backend_supported(int backend) {
    switch (backend) {
        case FEC_BACKEND_BUILTIN:
            return 1;
        case FEC_BACKEND_JERASURE:
#ifdef HAVE_LIBERASURECODE
            return 1;
#else
            return 0;
#endif
        default:
            return 0;
    }
}

const char *udpc_fec_backend_name(int backend) {
    switch (backend) {
        case FEC_BACKEND_BUILTIN:
            return "builtin";
        case FEC_BACKEND_JERASURE:
            return "jerasure";
        default:
            return "unknown";
    }
}

int udpc_fec_backend_from_string(const char *name, int *backend) {
    if (!name || !backend)
        return -1;

    if (strcmp(name, "builtin") == 0 || strcmp(name, "legacy") == 0) {
        *backend = FEC_BACKEND_BUILTIN;
        return 0;
    }

    if (strcmp(name, "jerasure") == 0 || strcmp(name, "liberasurecode") == 0) {
        *backend = FEC_BACKEND_JERASURE;
        return 0;
    }

    return -1;
}

void udpc_fec_init(const struct net_config *config) {
    current_backend = config ? config->fec_backend : FEC_BACKEND_BUILTIN;
#ifdef HAVE_LIBERASURECODE
    if (current_backend == FEC_BACKEND_JERASURE) {
        lc_w = config && config->fec_jerasure_w ? config->fec_jerasure_w : 8;
        lc_hd = config ? config->fec_jerasure_hd : 0;
        lc_reset();
        return;
    }
#endif
    fec_init();
}

void udpc_fec_cleanup(void) {
#ifdef HAVE_LIBERASURECODE
    if (current_backend == FEC_BACKEND_JERASURE) {
        lc_reset();
    }
#endif
}

void udpc_fec_encode(const struct net_config *config,
                     unsigned int blockSize,
                     unsigned char **data_blocks,
                     unsigned int nr_data_blocks,
                     unsigned char **fec_blocks,
                     unsigned int nr_fec_blocks) {
#ifdef HAVE_LIBERASURECODE
    if (config && config->fec_backend == FEC_BACKEND_JERASURE) {
        ec_backend_t backend = NULL;

        if (nr_data_blocks == 0 || nr_fec_blocks == 0)
            return;
        if (nr_data_blocks + nr_fec_blocks > EC_MAX_FRAGMENTS)
            udpc_fatal(1, "liberasurecode: k+m=%u exceeds EC_MAX_FRAGMENTS=%u\n",
                       nr_data_blocks + nr_fec_blocks, EC_MAX_FRAGMENTS);

        lc_ensure_instance(config, (int)nr_data_blocks, (int)nr_fec_blocks);
        backend = liberasurecode_backend_instance_get_by_desc(lc_desc);
        if (!backend || !backend->common.ops || !backend->common.ops->ENCODE)
            udpc_fatal(1, "liberasurecode: backend encode unavailable\n");

        if (backend->common.ops->ENCODE(backend->desc.backend_desc,
                                        (char **)data_blocks,
                                        (char **)fec_blocks,
                                        (int)blockSize) < 0)
            udpc_fatal(1, "liberasurecode: encode failed\n");
        return;
    }
#endif
    (void)config;
    fec_encode(blockSize, data_blocks, nr_data_blocks, fec_blocks, nr_fec_blocks);
}

void udpc_fec_decode(const struct net_config *config,
                     unsigned int blockSize,
                     unsigned char **data_blocks,
                     unsigned int nr_data_blocks,
                     unsigned char **fec_blocks,
                     unsigned int *fec_block_nos,
                     unsigned int *erased_blocks,
                     unsigned short nr_fec_blocks) {
#ifdef HAVE_LIBERASURECODE
    if (config && config->fec_backend == FEC_BACKEND_JERASURE) {
        unsigned int i;
        unsigned int m = config->fec_redundancy;
        unsigned int missing_count = 0;
        char **parity_blocks = NULL;
        char **parity_alloc = NULL;
        int *missing_idxs = NULL;
        ec_backend_t backend = NULL;

        if (m == 0)
            udpc_fatal(1, "liberasurecode: receiver missing --fec settings\n");
        if (nr_data_blocks + m > EC_MAX_FRAGMENTS)
            udpc_fatal(1, "liberasurecode: k+m=%u exceeds EC_MAX_FRAGMENTS=%u\n",
                       nr_data_blocks + m, EC_MAX_FRAGMENTS);

        lc_ensure_instance(config, (int)nr_data_blocks, (int)m);
        backend = liberasurecode_backend_instance_get_by_desc(lc_desc);
        if (!backend || !backend->common.ops || !backend->common.ops->DECODE)
            udpc_fatal(1, "liberasurecode: backend decode unavailable\n");

        parity_blocks = calloc(m, sizeof(char *));
        parity_alloc = calloc(m, sizeof(char *));
        missing_idxs = calloc(nr_data_blocks + m + 1, sizeof(int));
        if (!parity_blocks || !parity_alloc || !missing_idxs)
            udpc_fatal(1, "liberasurecode: out of memory\n");

        for (i = 0; i < nr_fec_blocks; i++) {
            if (fec_block_nos[i] >= m)
                udpc_fatal(1, "liberasurecode: fec block index %u out of range\n",
                           fec_block_nos[i]);
            parity_blocks[fec_block_nos[i]] = (char *)fec_blocks[i];
        }

        for (i = 0; i < nr_fec_blocks; i++)
            missing_idxs[missing_count++] = (int)erased_blocks[i];

        for (i = 0; i < m; i++) {
            if (parity_blocks[i] == NULL) {
                parity_blocks[i] = malloc(blockSize);
                if (!parity_blocks[i])
                    udpc_fatal(1, "liberasurecode: out of memory\n");
                parity_alloc[i] = parity_blocks[i];
                missing_idxs[missing_count++] = (int)(nr_data_blocks + i);
            }
        }
        missing_idxs[missing_count] = -1;

        if (backend->common.ops->DECODE(backend->desc.backend_desc,
                                        (char **)data_blocks,
                                        parity_blocks,
                                        missing_idxs,
                                        (int)blockSize) < 0)
            udpc_fatal(1, "liberasurecode: decode failed\n");

        for (i = 0; i < m; i++)
            free(parity_alloc[i]);
        free(parity_blocks);
        free(parity_alloc);
        free(missing_idxs);
        return;
    }
#endif
    (void)config;
    fec_decode(blockSize, data_blocks, nr_data_blocks, fec_blocks,
               fec_block_nos, erased_blocks, nr_fec_blocks);
}

#endif /* BB_FEATURE_UDPCAST_FEC */
