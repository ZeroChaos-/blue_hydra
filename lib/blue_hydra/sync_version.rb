# The id of this database, made with it. Consumers of a sync see from it that the
# database is another one.
class BlueHydra::SyncVersion < Sequel::Model(BlueHydra::DB[BlueHydra::Database::SYNC_VERSIONS])
end
