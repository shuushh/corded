#ifndef MTPBridge_h
#define MTPBridge_h

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t bus_location;
    uint8_t devnum;
    uint16_t vendor_id;
    uint16_t product_id;
    char *name;
    char *model;
    char *serial;
} MTPDeviceInfoC;

typedef struct {
    uint32_t storage_id;
    uint64_t free_bytes;
    uint64_t max_bytes;
    char *description;
} MTPStorageInfoC;

typedef struct {
    uint32_t folder_id;
    uint32_t storage_id;
    char *name;
} MTPFolderInfoC;

typedef struct {
    uint32_t item_id;
    uint32_t parent_id;
    uint32_t storage_id;
    uint64_t filesize;
    int64_t modification_date;
    bool is_video;
    char *filename;
    char *folder_name;
} MTPFileInfoC;

/// Return 0 to continue transfer, non-zero to cancel.
typedef int (*MTPBridgeProgressCallback)(uint64_t sent, uint64_t total, void *context);

/// Streaming callback invoked as batches of media files are discovered.
/// Return 0 to continue scanning, non-zero to stop early.
typedef int (*MTPBridgeMediaBatchCallback)(const MTPFileInfoC *files, int count, void *context);

void mtp_bridge_init(void);
void mtp_bridge_close_active_session(void);
/// Signals any in-flight MTP scan/download to abort and attempts to close the active session
/// within `max_wait_ms` milliseconds without blocking the caller indefinitely.
void mtp_bridge_request_abort_and_close(int max_wait_ms);

/// Read-only USB bus check (does NOT claim any USB interface) for Apple iPhone/iPad devices.
bool mtp_bridge_has_apple_mobile_usb_device(void);

int mtp_bridge_detect_devices(MTPDeviceInfoC **out_devices, int *out_count);
void mtp_bridge_free_devices(MTPDeviceInfoC *devices, int count);

/// Opens MTP session and returns real model name, serial, storages, and top-level folders (<1s).
int mtp_bridge_inspect_storage(uint32_t bus_location,
                               uint8_t devnum,
                               char **out_model,
                               char **out_serial,
                               MTPStorageInfoC **out_storages,
                               int *out_storage_count,
                               MTPFolderInfoC **out_folders,
                               int *out_folder_count);
void mtp_bridge_free_storages(MTPStorageInfoC *storages, int count);
void mtp_bridge_free_folders(MTPFolderInfoC *folders, int count);
void mtp_bridge_free_string(char *str);

/// Streams photos/videos progressively. If target_folder_name is non-NULL and non-empty,
/// scans only that root folder; otherwise scans DCIM first, then Pictures, Movies, Download.
/// Returns 0 on complete scan, 1 if truncated by safety caps (15,000 items or depth 5), or -1 on error.
int mtp_bridge_stream_media(uint32_t bus_location,
                            uint8_t devnum,
                            const char *target_folder_name,
                            MTPBridgeMediaBatchCallback batch_cb,
                            void *context);

int mtp_bridge_get_thumbnail(uint32_t bus_location,
                             uint8_t devnum,
                             uint32_t item_id,
                             unsigned char **out_data,
                             unsigned int *out_size);
int mtp_bridge_get_partial_object(uint32_t bus_location,
                                  uint8_t devnum,
                                  uint32_t item_id,
                                  uint64_t offset,
                                  uint32_t max_bytes,
                                  unsigned char **out_data,
                                  unsigned int *out_size);
void mtp_bridge_free_bytes(unsigned char *data);

int mtp_bridge_download_file(uint32_t bus_location,
                             uint8_t devnum,
                             uint32_t item_id,
                             const char *dest_path,
                             MTPBridgeProgressCallback progress_cb,
                             void *context);

#ifdef __cplusplus
}
#endif

#endif /* MTPBridge_h */
