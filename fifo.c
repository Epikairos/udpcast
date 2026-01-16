#include "config.h"
#ifdef HAVE_STDLIB_H
#include <stdlib.h>
#endif
#include "libbb_udpcast.h"
#include "udpcast.h"
#include "fifo.h"

void udpc_initFifo(struct fifo *fifo, unsigned int blockSize)
{
    /* Keep enough space for receiver slices even at MAX_SLICE_SIZE. */
    fifo->dataBufSize = blockSize * MAX_SLICE_SIZE * 4;
    fifo->dataBuffer = xmalloc(fifo->dataBufSize+4096);
    fifo->dataBuffer += 4096 - (((unsigned long)fifo->dataBuffer) % 4096);

    /* Free memory queue is initially full */
    fifo->freeMemQueue = pc_makeProduconsum(fifo->dataBufSize, "free mem");
    pc_produce(fifo->freeMemQueue, fifo->dataBufSize);

    fifo->data = pc_makeProduconsum(fifo->dataBufSize, "receive");
}
