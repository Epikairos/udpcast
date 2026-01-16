#ifndef FEC_BACKEND_H
#define FEC_BACKEND_H

#ifdef BB_FEATURE_UDPCAST_FEC

struct net_config;

enum fec_backend_id {
    FEC_BACKEND_BUILTIN = 0,
    FEC_BACKEND_JERASURE = 1
};

int udpc_fec_backend_supported(int backend);
int udpc_fec_backend_from_string(const char *name, int *backend);
const char *udpc_fec_backend_name(int backend);

void udpc_fec_init(const struct net_config *config);
void udpc_fec_cleanup(void);
void udpc_fec_encode(const struct net_config *config,
                     unsigned int blockSize,
                     unsigned char **data_blocks,
                     unsigned int nr_data_blocks,
                     unsigned char **fec_blocks,
                     unsigned int nr_fec_blocks);
void udpc_fec_decode(const struct net_config *config,
                     unsigned int blockSize,
                     unsigned char **data_blocks,
                     unsigned int nr_data_blocks,
                     unsigned char **fec_blocks,
                     unsigned int *fec_block_nos,
                     unsigned int *erased_blocks,
                     unsigned short nr_fec_blocks);

#endif

#endif
