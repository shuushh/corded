#include "MTPBridge.h"
#include "libmtp.h"
#include "libusb.h"

#include <ctype.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static pthread_once_t g_mtp_init_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_mtp_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_usb_check_mutex = PTHREAD_MUTEX_INITIALIZER;
static libusb_context *g_usb_check_ctx = NULL;
static libusb_context *g_mtp_usb_ctx = NULL;
static atomic_bool g_mtp_abort_requested = false;
static atomic_int g_mtp_thumb_waiters = 0;

static LIBMTP_mtpdevice_t *g_active_device = NULL;
static uint32_t g_active_bus = 0;
static uint8_t g_active_devnum = 0;

typedef struct {
    uint32_t bus;
    uint8_t devnum;
    uint16_t vid;
    uint16_t pid;
    bool seen_this_scan;
} NonMTPUSBEntry;

#define MAX_NON_MTP_CACHE 32
static NonMTPUSBEntry g_non_mtp_cache[MAX_NON_MTP_CACHE];
static int g_non_mtp_cache_count = 0;

static bool is_cached_non_mtp_locked(uint32_t bus, uint8_t devnum, uint16_t vid, uint16_t pid) {
    for (int i = 0; i < g_non_mtp_cache_count; i++) {
        if (g_non_mtp_cache[i].bus == bus &&
            g_non_mtp_cache[i].devnum == devnum &&
            g_non_mtp_cache[i].vid == vid &&
            g_non_mtp_cache[i].pid == pid) {
            g_non_mtp_cache[i].seen_this_scan = true;
            return true;
        }
    }
    return false;
}

static void record_non_mtp_locked(uint32_t bus, uint8_t devnum, uint16_t vid, uint16_t pid) {
    if (is_cached_non_mtp_locked(bus, devnum, vid, pid)) return;
    if (g_non_mtp_cache_count < MAX_NON_MTP_CACHE) {
        NonMTPUSBEntry *e = &g_non_mtp_cache[g_non_mtp_cache_count++];
        e->bus = bus;
        e->devnum = devnum;
        e->vid = vid;
        e->pid = pid;
        e->seen_this_scan = true;
    }
}

static void prune_non_mtp_cache_locked(void) {
    int write_idx = 0;
    for (int i = 0; i < g_non_mtp_cache_count; i++) {
        if (g_non_mtp_cache[i].seen_this_scan) {
            g_non_mtp_cache[write_idx++] = g_non_mtp_cache[i];
        }
    }
    g_non_mtp_cache_count = write_idx;
}

static void mtp_init_impl(void) {
    LIBMTP_Set_Debug(LIBMTP_DEBUG_NONE);
    LIBMTP_Init();
}

void mtp_bridge_init(void) {
    pthread_once(&g_mtp_init_once, mtp_init_impl);
}

static void close_session_locked(void) {
    if (g_active_device != NULL) {
        LIBMTP_Release_Device(g_active_device);
        g_active_device = NULL;
        g_active_bus = 0;
        g_active_devnum = 0;
    }
}

void mtp_bridge_close_active_session(void) {
    pthread_mutex_lock(&g_mtp_mutex);
    close_session_locked();
    pthread_mutex_unlock(&g_mtp_mutex);
}

void mtp_bridge_request_abort_and_close(int max_wait_ms) {
    atomic_store(&g_mtp_abort_requested, true);
    int waited_ms = 0;
    const int step_ms = 10;
    while (waited_ms <= max_wait_ms) {
        if (pthread_mutex_trylock(&g_mtp_mutex) == 0) {
            close_session_locked();
            pthread_mutex_unlock(&g_mtp_mutex);
            return;
        }
        if (waited_ms >= max_wait_ms) {
            break;
        }
        usleep((useconds_t)(step_ms * 1000));
        waited_ms += step_ms;
    }
}

bool mtp_bridge_has_apple_mobile_usb_device(void) {
    pthread_mutex_lock(&g_usb_check_mutex);
    if (g_usb_check_ctx == NULL) {
        if (libusb_init(&g_usb_check_ctx) != 0 || g_usb_check_ctx == NULL) {
            g_usb_check_ctx = NULL;
            pthread_mutex_unlock(&g_usb_check_mutex);
            return false;
        }
    }

    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(g_usb_check_ctx, &list);
    bool found = false;

    for (ssize_t i = 0; i < cnt; i++) {
        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(list[i], &desc) == 0) {
            // Apple Inc. (0x05AC) iPhone / iPad / iPod Touch USB Product IDs (covers 0x1280-0x12CF mobile range)
            if (desc.idVendor == 0x05AC && desc.idProduct >= 0x1280 && desc.idProduct <= 0x12CF) {
                found = true;
                break;
            }
        }
    }

    if (list != NULL) {
        libusb_free_device_list(list, 1);
    }
    pthread_mutex_unlock(&g_usb_check_mutex);
    return found;
}

static char *dup_or_default(const char *src, const char *fallback) {
    const char *chosen = (src != NULL && src[0] != '\0') ? src : fallback;
    size_t len = strlen(chosen);
    char *copy = (char *)malloc(len + 1);
    if (copy != NULL) {
        memcpy(copy, chosen, len + 1);
    }
    return copy;
}

void mtp_bridge_free_string(char *str) {
    free(str);
}

static bool has_ci_ext(const char *filename, const char *ext) {
    if (filename == NULL || ext == NULL) return false;
    const char *dot = strrchr(filename, '.');
    if (dot == NULL || dot[1] == '\0') return false;
    dot++;
    while (*dot && *ext) {
        if (tolower((unsigned char)*dot) != tolower((unsigned char)*ext)) {
            return false;
        }
        dot++;
        ext++;
    }
    return (*dot == '\0' && *ext == '\0');
}

static int classify_mtp_media(const char *filename, LIBMTP_filetype_t filetype) {
    if (filename == NULL || filename[0] == '\0' || filename[0] == '.') {
        return 0;
    }
    if (filetype == LIBMTP_FILETYPE_FOLDER) {
        return 0;
    }
    if (has_ci_ext(filename, "mp4") || has_ci_ext(filename, "mov") ||
        has_ci_ext(filename, "m4v") || has_ci_ext(filename, "3gp") ||
        has_ci_ext(filename, "mkv") || has_ci_ext(filename, "avi") ||
        has_ci_ext(filename, "webm") || has_ci_ext(filename, "mts") ||
        has_ci_ext(filename, "m2ts") || has_ci_ext(filename, "hevc")) {
        return 2;
    }
    if (has_ci_ext(filename, "jpg") || has_ci_ext(filename, "jpeg") ||
        has_ci_ext(filename, "heic") || has_ci_ext(filename, "heif") ||
        has_ci_ext(filename, "png") || has_ci_ext(filename, "gif") ||
        has_ci_ext(filename, "webp") || has_ci_ext(filename, "dng") ||
        has_ci_ext(filename, "raw") || has_ci_ext(filename, "tif") ||
        has_ci_ext(filename, "tiff") || has_ci_ext(filename, "bmp")) {
        return 1;
    }
    if (LIBMTP_FILETYPE_IS_VIDEO(filetype) || LIBMTP_FILETYPE_IS_AUDIOVIDEO(filetype)) {
        return 2;
    }
    if (LIBMTP_FILETYPE_IS_IMAGE(filetype)) {
        return 1;
    }
    return 0;
}

static int folder_scan_priority(const char *name) {
    if (name == NULL) return 99;
    if (strcasecmp(name, "DCIM") == 0) return 0;
    if (strcasecmp(name, "Pictures") == 0) return 1;
    if (strcasecmp(name, "Movies") == 0) return 2;
    if (strcasecmp(name, "Download") == 0 || strcasecmp(name, "Downloads") == 0) return 3;
    if (strcasecmp(name, "Camera") == 0) return 0;
    if (strcasecmp(name, "Video") == 0 || strcasecmp(name, "Videos") == 0) return 2;
    return 99;
}

static bool usb_device_has_mtp_or_vendor_interface(libusb_device *dev) {
    struct libusb_config_descriptor *cfg = NULL;
    if (libusb_get_active_config_descriptor(dev, &cfg) != 0 || cfg == NULL) {
        if (libusb_get_config_descriptor(dev, 0, &cfg) != 0 || cfg == NULL) {
            return false;
        }
    }

    bool has_candidate = false;
    for (uint8_t i = 0; i < cfg->bNumInterfaces && !has_candidate; i++) {
        const struct libusb_interface *intf = &cfg->interface[i];
        for (int a = 0; a < intf->num_altsetting; a++) {
            uint8_t cls = intf->altsetting[a].bInterfaceClass;
            // 0x06 = Still Image (PTP/MTP), 0xFF = Vendor Specific (Android MTP/ADB)
            if (cls == LIBUSB_CLASS_IMAGE || cls == LIBUSB_CLASS_VENDOR_SPEC) {
                has_candidate = true;
                break;
            }
        }
    }

    libusb_free_config_descriptor(cfg);
    return has_candidate;
}

/// Apple-safe MTP detector that NEVER calls `LIBMTP_Detect_Raw_Devices()`, because upstream
/// `libmtp`'s global probe opens unknown USB devices (including Apple iPhones, VID 0x05AC)
/// and sends MS OS control transfers that stall macOS `ptpcamerad`.
static int detect_non_apple_raw_devices_locked(LIBMTP_raw_device_t **out_raw, int *out_count) {
    *out_raw = NULL;
    *out_count = 0;

    if (g_mtp_usb_ctx == NULL) {
        if (libusb_init(&g_mtp_usb_ctx) != 0 || g_mtp_usb_ctx == NULL) {
            g_mtp_usb_ctx = NULL;
            return -1;
        }
    }

    libusb_device **list = NULL;
    ssize_t cnt = libusb_get_device_list(g_mtp_usb_ctx, &list);
    if (cnt < 0 || list == NULL) {
        if (list != NULL) {
            libusb_free_device_list(list, 1);
        }
        return -1;
    }

    LIBMTP_device_entry_t *supported = NULL;
    int num_supported = 0;
    (void)LIBMTP_Get_Supported_Devices_List(&supported, &num_supported);

    for (int c = 0; c < g_non_mtp_cache_count; c++) {
        g_non_mtp_cache[c].seen_this_scan = false;
    }

    LIBMTP_raw_device_t *found = NULL;
    int found_count = 0;
    int found_cap = 0;

    for (ssize_t i = 0; i < cnt; i++) {
        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(list[i], &desc) != 0) {
            continue;
        }

        // NEVER probe Apple USB devices (0x05AC) or USB hubs
        if (desc.idVendor == 0x05AC || desc.bDeviceClass == LIBUSB_CLASS_HUB) {
            continue;
        }

        // Skip devices whose cached USB descriptors don't advertise PTP/MTP (0x06) or Vendor (0xFF)
        if (!usb_device_has_mtp_or_vendor_interface(list[i])) {
            continue;
        }

        uint32_t bus = (uint32_t)libusb_get_bus_number(list[i]);
        uint8_t devnum = libusb_get_device_address(list[i]);

        const LIBMTP_device_entry_t *known = NULL;
        if (supported != NULL && num_supported > 0) {
            for (int j = 0; j < num_supported; j++) {
                if (supported[j].vendor_id == desc.idVendor &&
                    supported[j].product_id == desc.idProduct) {
                    known = &supported[j];
                    break;
                }
            }
        }

        bool is_active = (g_active_device != NULL && g_active_bus == bus && g_active_devnum == devnum);
        bool is_mtp = is_active || (known != NULL);
        if (!is_mtp) {
            // Skip unknown non-Apple peripherals already confirmed non-MTP on this plug-in
            if (is_cached_non_mtp_locked(bus, devnum, desc.idVendor, desc.idProduct)) {
                continue;
            }
            // Probe ONLY this specific non-Apple candidate (bus, devnum)
            is_mtp = (LIBMTP_Check_Specific_Device((int)bus, (int)devnum) != 0);
            if (!is_mtp) {
                record_non_mtp_locked(bus, devnum, desc.idVendor, desc.idProduct);
            }
        }

        if (!is_mtp) {
            continue;
        }

        if (found_count >= found_cap) {
            int new_cap = found_cap == 0 ? 4 : found_cap * 2;
            LIBMTP_raw_device_t *grown = (LIBMTP_raw_device_t *)realloc(found, (size_t)new_cap * sizeof(LIBMTP_raw_device_t));
            if (grown == NULL) {
                continue;
            }
            found = grown;
            found_cap = new_cap;
        }

        LIBMTP_raw_device_t *entry = &found[found_count++];
        memset(entry, 0, sizeof(*entry));
        entry->device_entry.vendor = known ? known->vendor : NULL;
        entry->device_entry.vendor_id = desc.idVendor;
        entry->device_entry.product = known ? known->product : NULL;
        entry->device_entry.product_id = desc.idProduct;
        entry->device_entry.device_flags = known ? known->device_flags : 0U;
        entry->bus_location = bus;
        entry->devnum = devnum;
    }

    prune_non_mtp_cache_locked();
    libusb_free_device_list(list, 1);

    *out_raw = found;
    *out_count = found_count;
    return 0;
}

static LIBMTP_mtpdevice_t *open_device_locked(uint32_t bus_location, uint8_t devnum) {
    if (g_active_device != NULL && g_active_bus == bus_location && g_active_devnum == devnum) {
        return g_active_device;
    }

    close_session_locked();

    LIBMTP_raw_device_t *raw_devices = NULL;
    int num_raw = 0;
    if (detect_non_apple_raw_devices_locked(&raw_devices, &num_raw) != 0 || raw_devices == NULL || num_raw <= 0) {
        free(raw_devices);
        return NULL;
    }

    LIBMTP_mtpdevice_t *opened = NULL;
    for (int i = 0; i < num_raw; i++) {
        if (raw_devices[i].bus_location == bus_location && raw_devices[i].devnum == devnum) {
            opened = LIBMTP_Open_Raw_Device_Uncached(&raw_devices[i]);
            break;
        }
    }

    free(raw_devices);

    if (opened != NULL) {
        LIBMTP_Get_Storage(opened, LIBMTP_STORAGE_SORTBY_NOTSORTED);
        g_active_device = opened;
        g_active_bus = bus_location;
        g_active_devnum = devnum;
    }

    return opened;
}

int mtp_bridge_detect_devices(MTPDeviceInfoC **out_devices, int *out_count) {
    mtp_bridge_init();
    if (out_devices == NULL || out_count == NULL) return -1;
    *out_devices = NULL;
    *out_count = 0;

    pthread_mutex_lock(&g_mtp_mutex);

    LIBMTP_raw_device_t *raw_devices = NULL;
    int num_raw = 0;
    int rc = detect_non_apple_raw_devices_locked(&raw_devices, &num_raw);

    if (rc != 0) {
        free(raw_devices);
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    if (raw_devices == NULL || num_raw <= 0) {
        free(raw_devices);
        // Close stale session if device was unplugged
        close_session_locked();
        pthread_mutex_unlock(&g_mtp_mutex);
        return 0;
    }

    MTPDeviceInfoC *result = (MTPDeviceInfoC *)calloc((size_t)num_raw, sizeof(MTPDeviceInfoC));
    if (result == NULL) {
        free(raw_devices);
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    int valid_count = 0;
    for (int i = 0; i < num_raw; i++) {
        // Skip Apple USB devices (VID 0x05AC) handled by ImageCaptureCore
        if (raw_devices[i].device_entry.vendor_id == 0x05AC) {
            continue;
        }

        MTPDeviceInfoC *info = &result[valid_count];
        info->bus_location = raw_devices[i].bus_location;
        info->devnum = raw_devices[i].devnum;
        info->vendor_id = raw_devices[i].device_entry.vendor_id;
        info->product_id = raw_devices[i].device_entry.product_id;

        const char *vendor = raw_devices[i].device_entry.vendor;
        const char *product = raw_devices[i].device_entry.product;

        char fallback_name[256];
        if (vendor && product && vendor[0] && product[0]) {
            snprintf(fallback_name, sizeof(fallback_name), "%s %s", vendor, product);
        } else if (product && product[0]) {
            snprintf(fallback_name, sizeof(fallback_name), "%s", product);
        } else {
            snprintf(fallback_name, sizeof(fallback_name), "Android Device (USB %u:%u)",
                     raw_devices[i].bus_location, (unsigned)raw_devices[i].devnum);
        }

        char fallback_serial[64];
        snprintf(fallback_serial, sizeof(fallback_serial), "mtp-%04x-%04x-%u-%u",
                 info->vendor_id, info->product_id, info->bus_location, (unsigned)info->devnum);

        if (g_active_device != NULL &&
            g_active_bus == info->bus_location &&
            g_active_devnum == info->devnum) {
            char *friendly = LIBMTP_Get_Friendlyname(g_active_device);
            char *model = LIBMTP_Get_Modelname(g_active_device);
            char *serial = LIBMTP_Get_Serialnumber(g_active_device);

            const char *best_name = (model && model[0]) ? model : ((friendly && friendly[0]) ? friendly : fallback_name);
            info->name = dup_or_default(best_name, fallback_name);
            info->model = dup_or_default(model, fallback_name);
            info->serial = dup_or_default(serial, fallback_serial);

            if (friendly) LIBMTP_FreeMemory(friendly);
            if (model) LIBMTP_FreeMemory(model);
            if (serial) LIBMTP_FreeMemory(serial);
        } else {
            info->name = dup_or_default(fallback_name, "Android Device");
            info->model = dup_or_default(product, fallback_name);
            info->serial = dup_or_default(fallback_serial, "mtp-unknown");
        }

        valid_count++;
    }

    free(raw_devices);
    pthread_mutex_unlock(&g_mtp_mutex);

    if (valid_count == 0) {
        free(result);
        *out_devices = NULL;
        *out_count = 0;
        return 0;
    }

    *out_devices = result;
    *out_count = valid_count;
    return 0;
}

void mtp_bridge_free_devices(MTPDeviceInfoC *devices, int count) {
    if (devices == NULL) return;
    for (int i = 0; i < count; i++) {
        free(devices[i].name);
        free(devices[i].model);
        free(devices[i].serial);
    }
    free(devices);
}

int mtp_bridge_inspect_storage(uint32_t bus_location,
                               uint8_t devnum,
                               char **out_model,
                               char **out_serial,
                               MTPStorageInfoC **out_storages,
                               int *out_storage_count,
                               MTPFolderInfoC **out_folders,
                               int *out_folder_count) {
    mtp_bridge_init();
    if (out_model) *out_model = NULL;
    if (out_serial) *out_serial = NULL;
    if (out_storages) *out_storages = NULL;
    if (out_storage_count) *out_storage_count = 0;
    if (out_folders) *out_folders = NULL;
    if (out_folder_count) *out_folder_count = 0;

    pthread_mutex_lock(&g_mtp_mutex);
    LIBMTP_mtpdevice_t *device = open_device_locked(bus_location, devnum);
    if (device == NULL) {
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    // Refresh storage descriptors (important when user just unlocked phone and switched to File Transfer)
    int storage_rc = LIBMTP_Get_Storage(device, LIBMTP_STORAGE_SORTBY_NOTSORTED);
    if (storage_rc < 0 && device->storage == NULL) {
        close_session_locked();
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    char *model = LIBMTP_Get_Modelname(device);
    char *friendly = LIBMTP_Get_Friendlyname(device);
    char *serial = LIBMTP_Get_Serialnumber(device);

    if (out_model) {
        const char *best = (model && model[0]) ? model : ((friendly && friendly[0]) ? friendly : "Android Device");
        *out_model = dup_or_default(best, "Android Device");
    }
    if (out_serial) {
        *out_serial = dup_or_default(serial, "mtp-device");
    }
    if (model) LIBMTP_FreeMemory(model);
    if (friendly) LIBMTP_FreeMemory(friendly);
    if (serial) LIBMTP_FreeMemory(serial);

    // Collect storages
    int s_count = 0;
    for (LIBMTP_devicestorage_t *s = device->storage; s != NULL; s = s->next) {
        s_count++;
    }

    MTPStorageInfoC *storages = NULL;
    if (s_count > 0) {
        storages = (MTPStorageInfoC *)calloc((size_t)s_count, sizeof(MTPStorageInfoC));
        if (storages == NULL) {
            s_count = 0;
        } else {
            int idx = 0;
            for (LIBMTP_devicestorage_t *s = device->storage; s != NULL && idx < s_count; s = s->next) {
                storages[idx].storage_id = s->id;
                storages[idx].free_bytes = s->FreeSpaceInBytes;
                storages[idx].max_bytes = s->MaxCapacity;
                storages[idx].description = dup_or_default(s->StorageDescription, "Internal Storage");
                idx++;
            }
        }
    }

    // Collect root folders quickly (<0.5s)
    MTPFolderInfoC *folders = NULL;
    int f_count = 0;
    int f_cap = 0;

    for (LIBMTP_devicestorage_t *s = device->storage; s != NULL; s = s->next) {
        LIBMTP_file_t *root_items = LIBMTP_Get_Files_And_Folders(device, s->id, LIBMTP_FILES_AND_FOLDERS_ROOT);
        LIBMTP_file_t *curr = root_items;
        while (curr != NULL) {
            LIBMTP_file_t *next = curr->next;
            if (curr->filetype == LIBMTP_FILETYPE_FOLDER &&
                curr->filename != NULL && curr->filename[0] != '.' &&
                folder_scan_priority(curr->filename) < 99) {
                if (f_count >= f_cap) {
                    int new_cap = f_cap == 0 ? 16 : f_cap * 2;
                    MTPFolderInfoC *grown = (MTPFolderInfoC *)realloc(folders, (size_t)new_cap * sizeof(MTPFolderInfoC));
                    if (grown != NULL) {
                        folders = grown;
                        f_cap = new_cap;
                    }
                }
                if (f_count < f_cap) {
                    folders[f_count].folder_id = curr->item_id;
                    folders[f_count].storage_id = s->id;
                    folders[f_count].name = dup_or_default(curr->filename, "Folder");
                    f_count++;
                }
            }
            LIBMTP_destroy_file_t(curr);
            curr = next;
        }
    }

    pthread_mutex_unlock(&g_mtp_mutex);

    if (out_storages) *out_storages = storages;
    else mtp_bridge_free_storages(storages, s_count);
    if (out_storage_count) *out_storage_count = s_count;

    if (out_folders) *out_folders = folders;
    else mtp_bridge_free_folders(folders, f_count);
    if (out_folder_count) *out_folder_count = f_count;

    return 0;
}

void mtp_bridge_free_storages(MTPStorageInfoC *storages, int count) {
    if (storages == NULL) return;
    for (int i = 0; i < count; i++) {
        free(storages[i].description);
    }
    free(storages);
}

void mtp_bridge_free_folders(MTPFolderInfoC *folders, int count) {
    if (folders == NULL) return;
    for (int i = 0; i < count; i++) {
        free(folders[i].name);
    }
    free(folders);
}

typedef struct {
    MTPFileInfoC batch[40];
    int batch_count;
    int total_emitted;
    bool cancelled;
    bool truncated;
    LIBMTP_mtpdevice_t *device;
    uint32_t bus_location;
    uint8_t devnum;
    MTPBridgeMediaBatchCallback cb;
    void *ctx;
} StreamState;

static void yield_for_thumbnail_waiter_if_needed(StreamState *st) {
    if (st->cancelled || atomic_load(&g_mtp_abort_requested)) return;
    if (atomic_load(&g_mtp_thumb_waiters) <= 0) return;

    pthread_mutex_unlock(&g_mtp_mutex);
    usleep(12000);
    pthread_mutex_lock(&g_mtp_mutex);

    if (g_active_device != st->device ||
        g_active_bus != st->bus_location ||
        g_active_devnum != st->devnum ||
        atomic_load(&g_mtp_abort_requested)) {
        st->cancelled = true;
    }
}

static void stream_flush(StreamState *st) {
    if (st->batch_count <= 0) return;
    if (st->cb != NULL && !st->cancelled) {
        int stop = st->cb(st->batch, st->batch_count, st->ctx);
        if (stop != 0) {
            st->cancelled = true;
        }
    }
    for (int i = 0; i < st->batch_count; i++) {
        free(st->batch[i].filename);
        free(st->batch[i].folder_name);
        st->batch[i].filename = NULL;
        st->batch[i].folder_name = NULL;
    }
    st->batch_count = 0;
    yield_for_thumbnail_waiter_if_needed(st);
}

static void stream_emit(StreamState *st, const LIBMTP_file_t *f, int media_kind, const char *folder_path) {
    if (st->cancelled || atomic_load(&g_mtp_abort_requested)) return;
    if (st->total_emitted >= 15000) {
        st->truncated = true;
        return;
    }
    MTPFileInfoC *entry = &st->batch[st->batch_count++];
    entry->item_id = f->item_id;
    entry->parent_id = f->parent_id;
    entry->storage_id = f->storage_id;
    entry->filesize = f->filesize;
    entry->modification_date = (int64_t)f->modificationdate;
    entry->is_video = (media_kind == 2);
    entry->filename = dup_or_default(f->filename, "media_file");
    entry->folder_name = dup_or_default(folder_path, "Storage");
    st->total_emitted++;

    if (st->batch_count >= 25) {
        stream_flush(st);
    }
}

typedef struct {
    uint32_t item_id;
    char *rel_path;
} SubfolderEntry;

static char *join_rel_path(const char *parent, const char *child) {
    if (parent == NULL || parent[0] == '\0') {
        return dup_or_default(child, "Folder");
    }
    size_t plen = strlen(parent);
    size_t clen = strlen(child);
    char *joined = (char *)malloc(plen + 1 + clen + 1);
    if (joined != NULL) {
        memcpy(joined, parent, plen);
        joined[plen] = '/';
        memcpy(joined + plen + 1, child, clen + 1);
    }
    return joined;
}

static void stream_scan_folder(LIBMTP_mtpdevice_t *device,
                               uint32_t storage_id,
                               uint32_t parent_id,
                               const char *current_folder_path,
                               int depth,
                               int max_depth,
                               StreamState *st) {
    if (st->cancelled || atomic_load(&g_mtp_abort_requested)) {
        return;
    }
    if (depth > max_depth) {
        st->truncated = true;
        return;
    }
    if (st->total_emitted >= 15000) {
        st->truncated = true;
        return;
    }

    // Use LIBMTP_Get_Children (single fast GetObjectHandles USB packet) + reverse-order
    // LIBMTP_Get_Filemetadata so newest photos appear in < 1 second and cancellation is instant!
    uint32_t *children = NULL;
    int num_children = LIBMTP_Get_Children(device, storage_id, parent_id, &children);
    if (num_children <= 0 || children == NULL) {
        if (children != NULL) {
            LIBMTP_FreeMemory(children);
        }
        return;
    }

    SubfolderEntry *subfolders = NULL;
    int sub_count = 0;
    int sub_cap = 0;

    // Iterate newest object handles first so recent Camera photos/videos populate immediately
    for (int i = num_children - 1; i >= 0 && !st->cancelled && !atomic_load(&g_mtp_abort_requested); i--) {
        LIBMTP_file_t *meta = LIBMTP_Get_Filemetadata(device, children[i]);
        if (meta == NULL) continue;

        if (meta->filetype == LIBMTP_FILETYPE_FOLDER) {
            if (meta->filename != NULL && meta->filename[0] != '.') {
                if (sub_count >= sub_cap) {
                    int next_cap = sub_cap == 0 ? 16 : sub_cap * 2;
                    SubfolderEntry *grown = (SubfolderEntry *)realloc(subfolders, (size_t)next_cap * sizeof(SubfolderEntry));
                    if (grown != NULL) {
                        subfolders = grown;
                        sub_cap = next_cap;
                    }
                }
                if (sub_count < sub_cap) {
                    subfolders[sub_count].item_id = meta->item_id;
                    subfolders[sub_count].rel_path = join_rel_path(current_folder_path, meta->filename);
                    sub_count++;
                }
            }
        } else {
            int kind = classify_mtp_media(meta->filename, meta->filetype);
            if (kind > 0) {
                stream_emit(st, meta, kind, current_folder_path);
            }
        }

        LIBMTP_destroy_file_t(meta);

        if ((i & 31) == 0) {
            yield_for_thumbnail_waiter_if_needed(st);
        }
    }

    LIBMTP_FreeMemory(children);
    stream_flush(st);

    for (int i = 0; i < sub_count && !st->cancelled && !atomic_load(&g_mtp_abort_requested); i++) {
        stream_scan_folder(
            device,
            storage_id,
            subfolders[i].item_id,
            subfolders[i].rel_path ? subfolders[i].rel_path : current_folder_path,
            depth + 1,
            max_depth,
            st
        );
    }

    for (int i = 0; i < sub_count; i++) {
        free(subfolders[i].rel_path);
    }
    free(subfolders);
}

typedef struct {
    uint32_t folder_id;
    uint32_t storage_id;
    int priority;
    char *name;
} RootTarget;

static int cmp_root_target(const void *a, const void *b) {
    const RootTarget *ra = (const RootTarget *)a;
    const RootTarget *rb = (const RootTarget *)b;
    return ra->priority - rb->priority;
}

int mtp_bridge_stream_media(uint32_t bus_location,
                            uint8_t devnum,
                            const char *target_folder_name,
                            MTPBridgeMediaBatchCallback batch_cb,
                            void *context) {
    mtp_bridge_init();

    pthread_mutex_lock(&g_mtp_mutex);
    LIBMTP_mtpdevice_t *device = open_device_locked(bus_location, devnum);
    if (device == NULL) {
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    if (device->storage == NULL) {
        LIBMTP_Get_Storage(device, LIBMTP_STORAGE_SORTBY_NOTSORTED);
    }

    RootTarget *targets = NULL;
    int t_count = 0;
    int t_cap = 0;

    bool filter_specific = (target_folder_name != NULL && target_folder_name[0] != '\0');

    for (LIBMTP_devicestorage_t *s = device->storage; s != NULL; s = s->next) {
        LIBMTP_file_t *root_items = LIBMTP_Get_Files_And_Folders(device, s->id, LIBMTP_FILES_AND_FOLDERS_ROOT);
        LIBMTP_file_t *curr = root_items;
        while (curr != NULL) {
            LIBMTP_file_t *next = curr->next;
            if (curr->filetype == LIBMTP_FILETYPE_FOLDER && curr->filename != NULL && curr->filename[0] != '.') {
                int prio = folder_scan_priority(curr->filename);
                bool matches = filter_specific
                    ? (strcasecmp(curr->filename, target_folder_name) == 0)
                    : (prio < 99);
                if (matches) {
                    if (t_count >= t_cap) {
                        int new_cap = t_cap == 0 ? 16 : t_cap * 2;
                        RootTarget *grown = (RootTarget *)realloc(targets, (size_t)new_cap * sizeof(RootTarget));
                        if (grown != NULL) {
                            targets = grown;
                            t_cap = new_cap;
                        }
                    }
                    if (t_count < t_cap) {
                        targets[t_count].folder_id = curr->item_id;
                        targets[t_count].storage_id = s->id;
                        targets[t_count].priority = prio;
                        targets[t_count].name = dup_or_default(curr->filename, "Media");
                        t_count++;
                    }
                }
            }
            LIBMTP_destroy_file_t(curr);
            curr = next;
        }
    }

    if (t_count > 1) {
        qsort(targets, (size_t)t_count, sizeof(RootTarget), cmp_root_target);
    }

    StreamState st;
    memset(&st, 0, sizeof(st));
    st.device = device;
    st.bus_location = bus_location;
    st.devnum = devnum;
    st.cb = batch_cb;
    st.ctx = context;

    for (int i = 0; i < t_count && !st.cancelled; i++) {
        stream_scan_folder(device, targets[i].storage_id, targets[i].folder_id, targets[i].name, 1, 5, &st);
    }
    stream_flush(&st);

    for (int i = 0; i < t_count; i++) {
        free(targets[i].name);
    }
    free(targets);

    bool was_truncated = st.truncated;
    pthread_mutex_unlock(&g_mtp_mutex);
    return was_truncated ? 1 : 0;
}

int mtp_bridge_get_thumbnail(uint32_t bus_location,
                             uint8_t devnum,
                             uint32_t item_id,
                             unsigned char **out_data,
                             unsigned int *out_size) {
    mtp_bridge_init();
    if (out_data == NULL || out_size == NULL) return -1;
    *out_data = NULL;
    *out_size = 0;

    atomic_fetch_add(&g_mtp_thumb_waiters, 1);
    pthread_mutex_lock(&g_mtp_mutex);
    atomic_fetch_sub(&g_mtp_thumb_waiters, 1);

    LIBMTP_mtpdevice_t *device = open_device_locked(bus_location, devnum);
    if (device == NULL) {
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    unsigned char *raw_thumb = NULL;
    unsigned int raw_size = 0;
    int rc = LIBMTP_Get_Thumbnail(device, item_id, &raw_thumb, &raw_size);
    if (rc != 0) {
        LIBMTP_Clear_Errorstack(device);
    }
    pthread_mutex_unlock(&g_mtp_mutex);

    if (rc != 0 || raw_thumb == NULL || raw_size == 0) {
        if (raw_thumb != NULL) {
            LIBMTP_FreeMemory(raw_thumb);
        }
        return -1;
    }

    unsigned char *copy = (unsigned char *)malloc(raw_size);
    if (copy == NULL) {
        LIBMTP_FreeMemory(raw_thumb);
        return -1;
    }
    memcpy(copy, raw_thumb, raw_size);
    LIBMTP_FreeMemory(raw_thumb);

    *out_data = copy;
    *out_size = raw_size;
    return 0;
}

int mtp_bridge_get_partial_object(uint32_t bus_location,
                                  uint8_t devnum,
                                  uint32_t item_id,
                                  uint64_t offset,
                                  uint32_t max_bytes,
                                  unsigned char **out_data,
                                  unsigned int *out_size) {
    mtp_bridge_init();
    if (out_data == NULL || out_size == NULL || max_bytes == 0) return -1;
    *out_data = NULL;
    *out_size = 0;

    atomic_fetch_add(&g_mtp_thumb_waiters, 1);
    pthread_mutex_lock(&g_mtp_mutex);
    atomic_fetch_sub(&g_mtp_thumb_waiters, 1);

    LIBMTP_mtpdevice_t *device = open_device_locked(bus_location, devnum);
    if (device == NULL) {
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    if (!LIBMTP_Check_Capability(device, LIBMTP_DEVICECAP_GetPartialObject)) {
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    unsigned char *raw_data = NULL;
    unsigned int raw_size = 0;
    int rc = LIBMTP_GetPartialObject(device, item_id, offset, max_bytes, &raw_data, &raw_size);
    if (rc != 0) {
        LIBMTP_Clear_Errorstack(device);
    }
    pthread_mutex_unlock(&g_mtp_mutex);

    if (rc != 0 || raw_data == NULL || raw_size == 0) {
        if (raw_data != NULL) {
            LIBMTP_FreeMemory(raw_data);
        }
        return -1;
    }

    unsigned char *copy = (unsigned char *)malloc(raw_size);
    if (copy == NULL) {
        LIBMTP_FreeMemory(raw_data);
        return -1;
    }
    memcpy(copy, raw_data, raw_size);
    LIBMTP_FreeMemory(raw_data);

    *out_data = copy;
    *out_size = raw_size;
    return 0;
}

void mtp_bridge_free_bytes(unsigned char *data) {
    free(data);
}

typedef struct {
    MTPBridgeProgressCallback cb;
    void *ctx;
    bool cancelled_by_cb;
} ProgressAdapter;

static int mtp_progress_trampoline(uint64_t const sent, uint64_t const total, void const * const data) {
    if (atomic_load(&g_mtp_abort_requested)) {
        return 1;
    }
    ProgressAdapter *adapter = (ProgressAdapter *)data;
    if (adapter != NULL && adapter->cb != NULL) {
        int rc = adapter->cb(sent, total, adapter->ctx);
        if (rc != 0) {
            adapter->cancelled_by_cb = true;
        }
        return rc;
    }
    return 0;
}

int mtp_bridge_download_file(uint32_t bus_location,
                             uint8_t devnum,
                             uint32_t item_id,
                             const char *dest_path,
                             MTPBridgeProgressCallback progress_cb,
                             void *context) {
    mtp_bridge_init();
    if (dest_path == NULL || dest_path[0] == '\0') return -1;

    pthread_mutex_lock(&g_mtp_mutex);
    LIBMTP_mtpdevice_t *device = open_device_locked(bus_location, devnum);
    if (device == NULL) {
        pthread_mutex_unlock(&g_mtp_mutex);
        return -1;
    }

    ProgressAdapter adapter = { progress_cb, context, false };
    int rc = LIBMTP_Get_File_To_File(
        device,
        item_id,
        dest_path,
        progress_cb != NULL ? mtp_progress_trampoline : NULL,
        progress_cb != NULL ? &adapter : NULL
    );
    // Close potentially stale USB handle on unexpected I/O error so the next attempt re-opens cleanly
    if (rc != 0 && !adapter.cancelled_by_cb && !atomic_load(&g_mtp_abort_requested)) {
        close_session_locked();
    }
    pthread_mutex_unlock(&g_mtp_mutex);

    return rc;
}
