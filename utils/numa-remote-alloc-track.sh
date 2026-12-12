#!/bin/bash

set -e
set -o pipefail

if (( "$(id -u)" != 0 ))
then
    echo "ERROR: please run $0 by root user" 1>&2
    exit 1
fi

PAGE_SIZE="$(getconf PAGE_SIZE)"
MEMORY_BLOCK_SIZE_HEX="$(cat /sys/devices/system/memory/block_size_bytes)"
MEMORY_BLOCK_SIZE="$((16#$MEMORY_BLOCK_SIZE_HEX))"
PAGES_PER_MEMORY_BLOCK="$((MEMORY_BLOCK_SIZE / PAGE_SIZE))"

# adjust BPFTRACE_MAP_KEYS_MAX to a bigger value to store memory node keys
# user can adjust this variable to appropriate value to avoid dropping keys
# default: 4096
export BPFTRACE_MAP_KEYS_MAX=131070
export BPFTRACE_MAX_MAP_KEYS=131070

declare -A NUMA_NODE_MEMORY_BLOCK_MAP

function construct_numa_node_memory_block_map {
    for path in /sys/devices/system/node/node*/memory[0-9]*
    do
        memory_block_name="$(basename "$path")"
        numa_node_name="$(basename "$(dirname "$path")")"

        memory_block_id="${memory_block_name#memory}"
        numa_node_id="${numa_node_name#node}"

        # key: memory block ID
        # value: NUMA node ID
        NUMA_NODE_MEMORY_BLOCK_MAP["$memory_block_id"]="$numa_node_id"
    done
}

construct_numa_node_memory_block_map

# bail out if NUMA node map is empty
if (( ${#NUMA_NODE_MEMORY_BLOCK_MAP[@]} == 0 ))
then
    echo "ERROR: cannot find available NUMA node" 1>&2
    exit 1
fi

BPFTRACE_FILE="$(mktemp /tmp/numa-alloc.XXXXXX.bt)"
trap 'rm -f "$BPFTRACE_FILE"' EXIT

{
    echo 'BEGIN'
    echo '{'
    printf '    @pages_per_block = (uint64)%d;\n' "$PAGES_PER_MEMORY_BLOCK"
    for block_id in "${!NUMA_NODE_MEMORY_BLOCK_MAP[@]}"
    do
        node_id="${NUMA_NODE_MEMORY_BLOCK_MAP[$block_id]}"
        printf '    @memory_node[(uint64)%d] = (uint64)%d;\n' "$block_id" "$node_id"
    done

    echo '    printf("Tracing allocations; press Ctrl-C to stop.\n");'
    echo '}'
} > "$BPFTRACE_FILE"

cat >> "$BPFTRACE_FILE" <<'BPFTRACE'

tracepoint:kmem:mm_page_alloc {
    // convert args->pfn to signed integer to detect allocation failure
    if ((int64)args->pfn >= 0) {
        $block_id = args->pfn / @pages_per_block;
        $node_id = @memory_node[$block_id];

        if ($node_id != numaid) {
            // ref.: https://docs.kernel.org/6.14/core-api/mm-api.html?#c.alloc_pages
            @remote_alloc[comm, tid, pid, cpu, numaid, $node_id] = sum((uint64)1 << args->order);
        }
    }
}

END {
    printf("\nRemote Allocated Pages: [COMM, TID, PID, CPU ID, NUMA NODE ID, ALLOCATED MEMORY NUMA NODE ID]\n");
    print(@remote_alloc);

    clear(@remote_alloc);
    clear(@memory_node);
    clear(@pages_per_block);
}
BPFTRACE

bpftrace "$BPFTRACE_FILE"
