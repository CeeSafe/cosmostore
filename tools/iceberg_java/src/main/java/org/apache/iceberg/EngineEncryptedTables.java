package org.apache.iceberg;

import java.nio.ByteBuffer;
import java.util.Map;

import org.apache.iceberg.encryption.EncryptingFileIO;
import org.apache.iceberg.encryption.EncryptionManager;
import org.apache.iceberg.encryption.KeyManagementClient;
import org.apache.iceberg.encryption.StandardEncryptionManager;
import org.apache.iceberg.io.FileIO;
import org.apache.iceberg.io.LocationProvider;

/**
 * A table of Iceberg Java 1.10's REST catalog encrypted by its engine, as an engine wires it itself (cosmostore
 * ADR-0169): the catalog's table operations, their {@code encryption()} a {@link StandardEncryptionManager} and their
 * {@code io()} an {@link EncryptingFileIO}. Its data files are then written Parquet AES_GCM_V1 and its manifests
 * AES-GCM streams, each with its key in the entry that names it, and read back the same way.
 *
 * <p>Iceberg 1.10 calls no KMS when it writes or reads such a table; the client given here refuses every call, so
 * that one would show.
 */
public final class EngineEncryptedTables {
    private EngineEncryptedTables() {}

    /** A KMS client for a manager that never calls it. */
    static final class NoKms implements KeyManagementClient {
        @Override
        public ByteBuffer wrapKey(ByteBuffer key, String wrappingKeyId) {
            throw new UnsupportedOperationException("the check's engine calls no KMS");
        }

        @Override
        public ByteBuffer unwrapKey(ByteBuffer wrappedKey, String wrappingKeyId) {
            throw new UnsupportedOperationException("the check's engine calls no KMS");
        }

        @Override
        public void initialize(Map<String, String> properties) {}
    }

    /** `ops`, encrypting with keys of `keyLength` bytes. */
    static final class Encrypting implements TableOperations {
        private final TableOperations ops;
        private final EncryptionManager encryption;
        private final FileIO io;

        Encrypting(TableOperations ops, int keyLength) {
            this.ops = ops;
            this.encryption = new StandardEncryptionManager("unused", keyLength, new NoKms());
            this.io = EncryptingFileIO.combine(ops.io(), encryption);
        }

        @Override public TableMetadata current() { return ops.current(); }
        @Override public TableMetadata refresh() { return ops.refresh(); }
        @Override public void commit(TableMetadata base, TableMetadata metadata) { ops.commit(base, metadata); }
        @Override public FileIO io() { return io; }
        @Override public EncryptionManager encryption() { return encryption; }
        @Override public String metadataFileLocation(String fileName) { return ops.metadataFileLocation(fileName); }
        @Override public LocationProvider locationProvider() { return ops.locationProvider(); }
        @Override public long newSnapshotId() { return ops.newSnapshotId(); }
    }

    /** `table` as its engine sees it: encrypting under keys of `keyLength` bytes. */
    public static Table of(Table table, int keyLength) {
        TableOperations ops = ((HasTableOperations) table).operations();
        return new BaseTable(new Encrypting(ops, keyLength), table.name());
    }

    /** The encryption manager of a table made by {@link #of}. */
    public static EncryptionManager encryption(Table table) {
        return ((HasTableOperations) table).operations().encryption();
    }
}
