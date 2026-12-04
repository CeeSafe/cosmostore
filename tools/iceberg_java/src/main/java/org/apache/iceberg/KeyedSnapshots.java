package org.apache.iceberg;

/**
 * A snapshot naming an encryption key by its {@code key-id} (Iceberg v3, cosmostore ADR-0167), as an engine that
 * encrypts its table commits one. Iceberg Java 1.10's REST catalog writes no such snapshot itself, and the snapshot's
 * constructor is not public, hence this class in Iceberg's package.
 */
public final class KeyedSnapshots {
    private KeyedSnapshots() {}

    /** A snapshot after `base`'s current one, of its manifest list and no new rows, naming key `keyId`. */
    public static Snapshot keyed(TableMetadata base, String keyId) {
        Snapshot current = base.currentSnapshot();
        return new BaseSnapshot(
            base.nextSequenceNumber(),
            current.snapshotId() + 1,
            current.snapshotId(),
            System.currentTimeMillis(),
            DataOperations.APPEND,
            java.util.Map.of("operation", DataOperations.APPEND),
            current.schemaId(),
            current.manifestListLocation(),
            base.nextRowId(),
            0L,
            keyId);
    }
}
