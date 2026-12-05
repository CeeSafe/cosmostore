package org.apache.iceberg;

import org.apache.iceberg.encryption.EncryptingFileIO;
import org.apache.iceberg.encryption.EncryptionManager;
import org.apache.iceberg.encryption.EncryptionUtil;
import org.apache.iceberg.encryption.KeyManagementClient;
import org.apache.iceberg.io.FileIO;
import org.apache.iceberg.io.LocationProvider;

/**
 * A table encrypted by its engine as Iceberg Java 1.12 does it with KMS-wrapped keys (cosmostore ADR-0173): the
 * catalog's table operations, their {@code encryption()} a {@code StandardEncryptionManager} built as Iceberg builds
 * one ({@code EncryptionUtil.createEncryptionManager}) from the table's current {@code encryption-keys}, its
 * {@code encryption.key-id} and {@code encryption.data-key-length}, and the KMS client given; their {@code io()} an
 * {@code EncryptingFileIO} over it. Iceberg's REST catalog wires none of this itself.
 *
 * <p>The manager is made again whenever the table's metadata changes, so that it knows the keys each commit adds
 * (a manifest list's key, and a key-encryption key when one is made), as a catalog that wires encryption keeps it.
 */
public final class WrappedTables {
    private WrappedTables() {}

    static final class Encrypting implements TableOperations {
        private final TableOperations ops;
        private final KeyManagementClient kms;
        private TableMetadata seen;
        private EncryptionManager encryption;
        private FileIO io;

        Encrypting(TableOperations ops, KeyManagementClient kms) {
            this.ops = ops;
            this.kms = kms;
        }

        private synchronized void track() {
            TableMetadata now = ops.current();
            if (now != seen || encryption == null) {
                seen = now;
                encryption = EncryptionUtil.createEncryptionManager(now.encryptionKeys(), now.properties(), kms);
                io = EncryptingFileIO.combine(ops.io(), encryption);
            }
        }

        @Override public TableMetadata current() { return ops.current(); }
        @Override public TableMetadata refresh() { return ops.refresh(); }
        @Override public void commit(TableMetadata base, TableMetadata metadata) { ops.commit(base, metadata); }
        @Override public FileIO io() { track(); return io; }
        @Override public EncryptionManager encryption() { track(); return encryption; }
        @Override public String metadataFileLocation(String fileName) { return ops.metadataFileLocation(fileName); }
        @Override public LocationProvider locationProvider() { return ops.locationProvider(); }
        @Override public long newSnapshotId() { return ops.newSnapshotId(); }
    }

    /** `table` as its engine sees it, its keys wrapped through `kms`. */
    public static Table of(Table table, KeyManagementClient kms) {
        TableOperations ops = ((HasTableOperations) table).operations();
        return new BaseTable(new Encrypting(ops, kms), table.name());
    }

    /** The plain operations under a table made by {@link #of}: its files as stored. */
    public static FileIO plainIo(Table table) {
        return ((Encrypting) ((HasTableOperations) table).operations()).ops.io();
    }
}
