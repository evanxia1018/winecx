/*  Bus like function for mac HID devices
 *
 * Copyright 2016 CodeWeavers, Aric Stewart
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#if 0
#pragma makedep unix
#endif

#include "config.h"

#include <stdarg.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#define DWORD UInt32
#define LPDWORD UInt32*
#define LONG SInt32
#define LPLONG SInt32*
#define E_PENDING __carbon_E_PENDING
#define ULONG __carbon_ULONG
#define E_INVALIDARG __carbon_E_INVALIDARG
#define E_OUTOFMEMORY __carbon_E_OUTOFMEMORY
#define E_HANDLE __carbon_E_HANDLE
#define E_ACCESSDENIED __carbon_E_ACCESSDENIED
#define E_UNEXPECTED __carbon_E_UNEXPECTED
#define E_FAIL __carbon_E_FAIL
#define E_ABORT __carbon_E_ABORT
#define E_POINTER __carbon_E_POINTER
#define E_NOINTERFACE __carbon_E_NOINTERFACE
#define E_NOTIMPL __carbon_E_NOTIMPL
#define S_FALSE __carbon_S_FALSE
#define S_OK __carbon_S_OK
#define HRESULT_FACILITY __carbon_HRESULT_FACILITY
#define IS_ERROR __carbon_IS_ERROR
#define FAILED __carbon_FAILED
#define SUCCEEDED __carbon_SUCCEEDED
#define MAKE_HRESULT __carbon_MAKE_HRESULT
#define HRESULT __carbon_HRESULT
#define STDMETHODCALLTYPE __carbon_STDMETHODCALLTYPE
#define PAGE_SHIFT __carbon_PAGE_SHIFT
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <dispatch/dispatch.h>
#undef ULONG
#undef E_INVALIDARG
#undef E_OUTOFMEMORY
#undef E_HANDLE
#undef E_ACCESSDENIED
#undef E_UNEXPECTED
#undef E_FAIL
#undef E_ABORT
#undef E_POINTER
#undef E_NOINTERFACE
#undef E_NOTIMPL
#undef S_FALSE
#undef S_OK
#undef HRESULT_FACILITY
#undef IS_ERROR
#undef FAILED
#undef SUCCEEDED
#undef MAKE_HRESULT
#undef HRESULT
#undef STDMETHODCALLTYPE
#undef DWORD
#undef LPDWORD
#undef LONG
#undef LPLONG
#undef E_PENDING
#undef PAGE_SHIFT
#endif /* __APPLE__ */

#include <pthread.h>

#include "ntstatus.h"
#include "windef.h"
#include "winbase.h"
#include "winternl.h"
#include "winioctl.h"
#include "ddk/wdm.h"
#include "ddk/hidtypes.h"
#include "wine/debug.h"

#include "unix_private.h"

WINE_DEFAULT_DEBUG_CHANNEL(hid);
#ifdef __APPLE__

const char *debugstr_cf(CFTypeRef t)
{
    CFStringRef s;
    const char* ret;

    if (!t) return "(null)";

    if (CFGetTypeID(t) == CFStringGetTypeID())
        s = CFStringCreateWithFormat(NULL, NULL, CFSTR("\"%@\""), t);
    else
        s = CFCopyDescription(t);
    ret = CFStringGetCStringPtr(s, kCFStringEncodingUTF8);
    if (ret) ret = __wine_dbg_strdup(ret);
    if (!ret)
    {
        char buf[300];
        CFStringGetCString(s, buf, sizeof(buf), kCFStringEncodingUTF8);
        ret = __wine_dbg_strdup(buf);
    }
    CFRelease(s);
    return ret;
}

static pthread_mutex_t iohid_cs = PTHREAD_MUTEX_INITIALIZER;

static IOHIDManagerRef hid_manager;
static CFRunLoopRef run_loop;
static struct list event_queue = LIST_INIT(event_queue);
static struct list device_list = LIST_INIT(device_list);
static const struct bus_options *options;

struct iohid_device
{
    struct unix_device unix_device;
    IOHIDDeviceRef device;
    uint8_t *buffer;
};

static inline struct iohid_device *impl_from_unix_device(struct unix_device *iface)
{
    return CONTAINING_RECORD(iface, struct iohid_device, unix_device);
}

static struct iohid_device *find_device_from_iohid(IOHIDDeviceRef IOHIDDevice)
{
    struct iohid_device *impl;

    LIST_FOR_EACH_ENTRY(impl, &device_list, struct iohid_device, unix_device.entry)
        if (impl->device == IOHIDDevice) return impl;

    return NULL;
}

static void CFStringToWSTR(CFStringRef cstr, LPWSTR wstr, int length)
{
    int len = min(CFStringGetLength(cstr), length - 1);
    CFStringGetCharacters(cstr, CFRangeMake(0, len), (UniChar*)wstr);
    wstr[len] = 0;
}

static DWORD CFNumberToDWORD(CFNumberRef num)
{
    int dwNum = 0;
    if (num)
        CFNumberGetValue(num, kCFNumberIntType, &dwNum);
    return dwNum;
}

static void handle_IOHIDDeviceIOHIDReportCallback(void *context,
        IOReturn result, void *sender, IOHIDReportType type,
        uint32_t reportID, uint8_t *report, CFIndex report_length)
{
    struct unix_device *iface = (struct unix_device *)context;
    bus_event_queue_input_report(&event_queue, iface, report, report_length);
}

static void iohid_device_destroy(struct unix_device *iface)
{
}

static NTSTATUS iohid_device_start(struct unix_device *iface)
{
    DWORD length;
    struct iohid_device *impl = impl_from_unix_device(iface);
    CFNumberRef num;

    num = IOHIDDeviceGetProperty(impl->device, CFSTR(kIOHIDMaxInputReportSizeKey));
    length = CFNumberToDWORD(num);
    impl->buffer = malloc(length);

    IOHIDDeviceRegisterInputReportCallback(impl->device, impl->buffer, length, handle_IOHIDDeviceIOHIDReportCallback, iface);
    return STATUS_SUCCESS;
}

static void iohid_device_stop(struct unix_device *iface)
{
    struct iohid_device *impl = impl_from_unix_device(iface);

    IOHIDDeviceRegisterInputReportCallback(impl->device, NULL, 0, NULL, NULL);

    pthread_mutex_lock(&iohid_cs);
    list_remove(&impl->unix_device.entry);
    pthread_mutex_unlock(&iohid_cs);
}

static NTSTATUS iohid_device_get_report_descriptor(struct unix_device *iface, BYTE *buffer,
                                                   UINT length, UINT *out_length)
{
    struct iohid_device *impl = impl_from_unix_device(iface);
    CFDataRef data = IOHIDDeviceGetProperty(impl->device, CFSTR(kIOHIDReportDescriptorKey));
    int data_length = CFDataGetLength(data);
    const UInt8 *ptr;

    *out_length = data_length;
    if (length < data_length)
        return STATUS_BUFFER_TOO_SMALL;

    ptr = CFDataGetBytePtr(data);
    memcpy(buffer, ptr, data_length);
    return STATUS_SUCCESS;
}

static void iohid_device_set_output_report(struct unix_device *iface, HID_XFER_PACKET *packet, IO_STATUS_BLOCK *io)
{
    IOReturn result;
    struct iohid_device *impl = impl_from_unix_device(iface);
    result = IOHIDDeviceSetReport(impl->device, kIOHIDReportTypeOutput, packet->reportId,
                                  packet->reportBuffer, packet->reportBufferLen);
    if (result == kIOReturnSuccess)
    {
        io->Information = packet->reportBufferLen;
        io->Status = STATUS_SUCCESS;
    }
    else
    {
        io->Information = 0;
        io->Status = STATUS_UNSUCCESSFUL;
    }
}

static void iohid_device_get_feature_report(struct unix_device *iface, HID_XFER_PACKET *packet, IO_STATUS_BLOCK *io)
{
    IOReturn ret;
    CFIndex report_length = packet->reportBufferLen;
    struct iohid_device *impl = impl_from_unix_device(iface);

    ret = IOHIDDeviceGetReport(impl->device, kIOHIDReportTypeFeature, packet->reportId,
                               packet->reportBuffer, &report_length);
    if (ret == kIOReturnSuccess)
    {
        io->Information = report_length;
        io->Status = STATUS_SUCCESS;
    }
    else
    {
        io->Information = 0;
        io->Status = STATUS_UNSUCCESSFUL;
    }
}

static void iohid_device_set_feature_report(struct unix_device *iface, HID_XFER_PACKET *packet, IO_STATUS_BLOCK *io)
{
    IOReturn result;
    struct iohid_device *impl = impl_from_unix_device(iface);

    result = IOHIDDeviceSetReport(impl->device, kIOHIDReportTypeFeature, packet->reportId,
                                  packet->reportBuffer, packet->reportBufferLen);
    if (result == kIOReturnSuccess)
    {
        io->Information = packet->reportBufferLen;
        io->Status = STATUS_SUCCESS;
    }
    else
    {
        io->Information = 0;
        io->Status = STATUS_UNSUCCESSFUL;
    }
}

static const struct raw_device_vtbl iohid_device_vtbl =
{
    iohid_device_destroy,
    iohid_device_start,
    iohid_device_stop,
    iohid_device_get_report_descriptor,
    iohid_device_set_output_report,
    iohid_device_get_feature_report,
    iohid_device_set_feature_report,
};

static io_service_t get_parent_class_object(io_service_t dev, const io_name_t class_name)
{
    io_service_t tmp = dev, tmp2 = 0;

    while (!IORegistryEntryGetParentEntry(tmp, kIOServicePlane, &tmp2))
    {
        if (tmp != dev) IOObjectRelease(tmp);
        tmp = tmp2;
        if (IOObjectConformsTo(tmp, class_name)) return tmp;
    }
    if (tmp && tmp != dev) IOObjectRelease(tmp);
    return 0;
}

static BOOL get_ioregistry_number_value(io_service_t dev, CFStringRef property, UINT *val)
{
    CFDataRef data;
    BOOL ret;

    *val = 0;
    if (!(data = IORegistryEntryCreateCFProperty(dev, property, kCFAllocatorDefault, 0)))
    {
        WARN("Failed to get property %s.\n", debugstr_cf(property));
        return FALSE;
    }

    if ((ret = (CFGetTypeID(data) == CFNumberGetTypeID())))
        *val = CFNumberToDWORD((CFNumberRef)data);
    if (!ret) ERR("Got wrong data type %lu for property %s.\n", CFGetTypeID(data), debugstr_cf(property));
    CFRelease(data);
    return ret;
}

static UINT get_usb_device_number_of_interfaces(io_service_t usb_host_iface)
{
    io_service_t parent, child = 0;
    io_iterator_t iterator = 0;
    UINT iface_count = 0;

    if (IORegistryEntryGetParentEntry(usb_host_iface, kIOServicePlane, &parent))
    {
        ERR("Failed to get parent.\n");
        return -1;
    }

    if (IORegistryEntryGetChildIterator(parent, kIOServicePlane, &iterator))
    {
        ERR("Failed to get child iterator.\n");
        IOObjectRelease(parent);
        return -1;
    }

    while ((child = IOIteratorNext(iterator)))
    {
        if (IOObjectConformsTo(child, kIOUSBHostInterfaceClassName)
                || IOObjectConformsTo(child, kIOUSBInterfaceClassName))
            iface_count++;
        IOObjectRelease(child);
    }

    IOObjectRelease(parent);
    IOObjectRelease(iterator);
    return (iface_count != 0) ? iface_count : -1;
}

static void get_usb_device_info(io_service_t usb_hid_dev, struct device_desc *desc)
{
    UINT class = 0, subclass = 0, protocol = 0, num_ifaces = 0, iface_num = -1;
    io_service_t usb_host_iface = 0;
    BOOL ret = FALSE;

    if (!(usb_host_iface = get_parent_class_object(usb_hid_dev, kIOUSBHostInterfaceClassName))
            && !(usb_host_iface = get_parent_class_object(usb_hid_dev, kIOUSBInterfaceClassName)))
    {
        ERR("Failed to get IOUSBHostInterface class object.\n");
        goto exit;
    }

    if (!(ret = get_ioregistry_number_value(usb_host_iface, CFSTR(kUSBHostMatchingPropertyInterfaceClass), &class))) goto exit;
    if (!(ret = get_ioregistry_number_value(usb_host_iface, CFSTR(kUSBHostMatchingPropertyInterfaceSubClass), &subclass))) goto exit;
    if (!(ret = get_ioregistry_number_value(usb_host_iface, CFSTR(kUSBHostMatchingPropertyInterfaceProtocol), &protocol))) goto exit;
    if ((num_ifaces = get_usb_device_number_of_interfaces(usb_host_iface)) == 1) iface_num = -1;
    else if (!(ret = get_ioregistry_number_value(usb_host_iface, CFSTR(kUSBHostMatchingPropertyInterfaceNumber), &iface_num))) goto exit;

    desc->bus_id = ((class & 0xff) << 16) | ((subclass & 0xff) << 8) | (protocol & 0xff);
    desc->interface = iface_num;
exit:
    if (usb_host_iface) IOObjectRelease(usb_host_iface);
    if (!ret) desc->bus_type = BUS_TYPE_UNKNOWN;
}

static void handle_DeviceMatchingCallback(void *context, IOReturn result, void *sender, IOHIDDeviceRef IOHIDDevice)
{
    struct device_desc desc =
    {
        .interface = -1, .bus_id = -1, .is_hidraw = TRUE,
    };
    struct iohid_device *impl;
    USAGE_AND_PAGE usages;
    CFStringRef str;

    usages.UsagePage = CFNumberToDWORD(IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDPrimaryUsagePageKey)));
    usages.Usage = CFNumberToDWORD(IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDPrimaryUsageKey)));

    desc.vid = CFNumberToDWORD(IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDVendorIDKey)));
    desc.pid = CFNumberToDWORD(IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDProductIDKey)));
    desc.version = CFNumberToDWORD(IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDVersionNumberKey)));
    desc.uid = CFNumberToDWORD(IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDLocationIDKey)));

    if ((str = IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDTransportKey))))
    {
        if (!CFStringCompare(str, CFSTR(kIOHIDTransportBluetoothValue), 0) ||
                            !CFStringCompare(str, CFSTR(kIOHIDTransportBluetoothLowEnergyValue), 0))
            desc.bus_type = BUS_TYPE_BLUETOOTH;
        else if (!CFStringCompare(str, CFSTR(kIOHIDTransportUSBValue), 0))
            desc.bus_type = BUS_TYPE_USB;
    }

    if (usages.UsagePage != HID_USAGE_PAGE_GENERIC ||
        !(usages.Usage == HID_USAGE_GENERIC_JOYSTICK || usages.Usage == HID_USAGE_GENERIC_GAMEPAD))
    {
        /* winebus isn't currently meant to handle anything but these, and
         * opening keyboards, mice, or the Touch Bar on older MacBooks triggers
         * a permissions dialog for input monitoring.
         */
        WARN("Ignoring HID device %p (vid %04x, pid %04x): not a joystick or gamepad\n", IOHIDDevice, desc.vid, desc.pid);
        return;
    }

    if (desc.bus_type == BUS_TYPE_USB) get_usb_device_info(IOHIDDeviceGetService(IOHIDDevice), &desc);

    if (IOHIDDeviceOpen(IOHIDDevice, 0) != kIOReturnSuccess)
    {
        ERR("Failed to open HID device %p (vid %04x, pid %04x)\n", IOHIDDevice, desc.vid, desc.pid);
        return;
    }
    IOHIDDeviceScheduleWithRunLoop(IOHIDDevice, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);

    str = IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDManufacturerKey));
    if (str) CFStringToWSTR(str, desc.manufacturer, ARRAY_SIZE(desc.manufacturer));
    str = IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDProductKey));
    if (str) CFStringToWSTR(str, desc.product, ARRAY_SIZE(desc.product));
    str = IOHIDDeviceGetProperty(IOHIDDevice, CFSTR(kIOHIDSerialNumberKey));
    if (str) CFStringToWSTR(str, desc.serialnumber, ARRAY_SIZE(desc.serialnumber));

    if (IOHIDDeviceConformsTo(IOHIDDevice, kHIDPage_GenericDesktop, kHIDUsage_GD_GamePad) ||
       IOHIDDeviceConformsTo(IOHIDDevice, kHIDPage_GenericDesktop, kHIDUsage_GD_Joystick))
    {
        if (is_xbox_gamepad(desc.vid, desc.pid))
            desc.is_gamepad = TRUE;
    }

    TRACE("dev %p, desc %s.\n", IOHIDDevice, debugstr_device_desc(&desc));

    if (!(impl = raw_device_create(&iohid_device_vtbl, sizeof(struct iohid_device)))) return;
    list_add_tail(&device_list, &impl->unix_device.entry);
    impl->device = IOHIDDevice;
    impl->buffer = NULL;

    bus_event_queue_device_created(&event_queue, &impl->unix_device, &desc);
}

static void handle_RemovalCallback(void *context, IOReturn result, void *sender, IOHIDDeviceRef IOHIDDevice)
{
    struct iohid_device *impl;

    TRACE("OS/X IOHID Device Removed %p\n", IOHIDDevice);
    IOHIDDeviceRegisterInputReportCallback(IOHIDDevice, NULL, 0, NULL, NULL);
    /* Note: Yes, we leak the buffer. But according to research there is no
             safe way to deallocate that buffer. */
    IOHIDDeviceUnscheduleFromRunLoop(IOHIDDevice, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    IOHIDDeviceClose(IOHIDDevice, 0);

    impl = find_device_from_iohid(IOHIDDevice);
    if (impl) bus_event_queue_device_removed(&event_queue, &impl->unix_device);
    else WARN("failed to find device for iohid device %p\n", IOHIDDevice);
}

NTSTATUS iohid_bus_init(void *args)
{
    TRACE("args %p\n", args);

    options = args;

    if (!(hid_manager = IOHIDManagerCreate(kCFAllocatorDefault, 0L)))
    {
        ERR("IOHID manager creation failed\n");
        return STATUS_UNSUCCESSFUL;
    }

    run_loop = CFRunLoopGetCurrent();

    IOHIDManagerSetDeviceMatching(hid_manager, NULL);
    IOHIDManagerRegisterDeviceMatchingCallback(hid_manager, handle_DeviceMatchingCallback, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(hid_manager, handle_RemovalCallback, NULL);
    IOHIDManagerScheduleWithRunLoop(hid_manager, run_loop, kCFRunLoopDefaultMode);
    return STATUS_SUCCESS;
}

NTSTATUS iohid_bus_wait(void *args)
{
    struct bus_event *result = args;
    CFRunLoopRunResult ret;

    /* cleanup previously returned event */
    bus_event_cleanup(result);

    do
    {
        if (bus_event_queue_pop(&event_queue, result)) return STATUS_PENDING;
        pthread_mutex_lock(&iohid_cs);
        ret = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 10, TRUE);
        pthread_mutex_unlock(&iohid_cs);
    } while (ret != kCFRunLoopRunStopped);

    TRACE("IOHID main loop exiting\n");
    bus_event_queue_destroy(&event_queue);
    IOHIDManagerRegisterDeviceMatchingCallback(hid_manager, NULL, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(hid_manager, NULL, NULL);
    CFRelease(hid_manager);
    return STATUS_SUCCESS;
}

NTSTATUS iohid_bus_stop(void *args)
{
    if (!run_loop) return STATUS_SUCCESS;

    IOHIDManagerUnscheduleFromRunLoop(hid_manager, run_loop, kCFRunLoopDefaultMode);
    CFRunLoopStop(run_loop);
    return STATUS_SUCCESS;
}

/* Rumble for USB Xbox One and Series controllers.
 *
 * SDL uses GCController for them, whose haptics report success but send the controller nothing (macOS 15 to 27,
 * https://github.com/libsdl-org/SDL/issues/16720). Apple's driver passes output report 1 on to the controller as
 * it is, so the GIP Direct Motor Command ([MS-GIPUSB]) gets there that way. If that ever changes, the report
 * fails and there is no rumble, as without this.
 *
 * IOHIDDeviceSetReport returns when the USB transfer is done, up to 5 ms later, or after 1 s if the controller
 * doesn't answer. It runs on a queue of its own to keep that away from the threads that handle input.
 */

#define GIP_REPORT_SIZE 13
#define GIP_INTERVAL_NS (10 * NSEC_PER_MSEC) /* between commands, as in SDL */

struct gip_rumble
{
    struct list entry;
    io_service_t service;
    dispatch_queue_t queue;

    /* only used on the queue */
    IOHIDDeviceRef device;
    dispatch_source_t timer;
    uint64_t last_time;
    BOOL running;

    pthread_mutex_t cs; /* protects the members below */
    BOOL queued;        /* gip_rumble_send will read the next two */
    BYTE levels[4];     /* left trigger, right trigger, rumble, buzz, in percent */
    BYTE duration;      /* in 10 ms units, 0 to stop */
    IOReturn status;    /* of the last report */
};

static pthread_mutex_t gip_rumble_cs = PTHREAD_MUTEX_INITIALIZER;
static struct list gip_rumble_list = LIST_INIT(gip_rumble_list);

static IOReturn gip_rumble_open(struct gip_rumble *rumble)
{
    IOHIDDeviceRef device;
    IOReturn ret;

    if (rumble->device) return kIOReturnSuccess;
    if (!(device = IOHIDDeviceCreate(kCFAllocatorDefault, rumble->service))) return kIOReturnNoDevice;
    if ((ret = IOHIDDeviceOpen(device, kIOHIDOptionsTypeNone))) CFRelease(device);
    else rumble->device = device;
    return ret;
}

static void gip_rumble_send(void *context)
{
    /* the third byte is a sequence number, the controller ignores a repeated one unless it is 0 */
    BYTE duration, packet[GIP_REPORT_SIZE] = {0x09, 0x00, 0x00, 0x09, 0x00, 0x0f};
    struct gip_rumble *rumble = context;
    uint64_t elapsed;
    IOReturn ret;

    elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - rumble->last_time;
    if (elapsed < GIP_INTERVAL_NS) usleep((GIP_INTERVAL_NS - elapsed) / NSEC_PER_USEC);

    pthread_mutex_lock(&rumble->cs);
    memcpy(packet + 6, rumble->levels, sizeof(rumble->levels));
    duration = rumble->duration;
    rumble->queued = FALSE;
    pthread_mutex_unlock(&rumble->cs);

    if (!duration && !rumble->running) return;
    /* the last byte, the repeat count, is 0: the motors stop by themselves after this time, even without Wine */
    packet[10] = duration ? duration : 0xff;

    if (!(ret = gip_rumble_open(rumble)) &&
        !(ret = IOHIDDeviceSetReport(rumble->device, kIOHIDReportTypeOutput, 1, packet, sizeof(packet))))
    {
        rumble->running = duration != 0;
        dispatch_source_set_timer(rumble->timer, duration ? dispatch_time(DISPATCH_TIME_NOW, duration * 10 * NSEC_PER_MSEC)
                                  : DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
    }
    rumble->last_time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    pthread_mutex_lock(&rumble->cs);
    rumble->status = ret;
    pthread_mutex_unlock(&rumble->cs);
}

/* the motors should have stopped by themselves now, make sure of it */
static void gip_rumble_timeout(void *context)
{
    struct gip_rumble *rumble = context;
    BOOL queued;

    pthread_mutex_lock(&rumble->cs);
    if (!(queued = rumble->queued))
    {
        memset(rumble->levels, 0, sizeof(rumble->levels));
        rumble->duration = 0;
    }
    pthread_mutex_unlock(&rumble->cs);

    if (!queued) gip_rumble_send(rumble);
}

static void gip_rumble_close(void *context)
{
    struct gip_rumble *rumble = context;

    dispatch_source_cancel(rumble->timer);
    if (!rumble->device) return;
    IOHIDDeviceClose(rumble->device, kIOHIDOptionsTypeNone);
    CFRelease(rumble->device);
}

/* SDL doesn't tell which HID device its controller is, so this only works, and otherwise returns NULL, when there
 * is exactly one USB Xbox controller that isn't taken yet. */
struct gip_rumble *gip_rumble_create(void)
{
    CFMutableDictionaryRef match, props;
    struct gip_rumble *rumble = NULL, *other;
    io_service_t service, found = 0;
    dispatch_queue_attr_t attr;
    io_iterator_t iterator;
    UINT size, count = 0;
    BOOL used;

    props = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
                                      &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(props, CFSTR("CFBundleIdentifier"), CFSTR("com.apple.gamecontroller.driver.XboxGamepad"));
    CFDictionarySetValue(props, CFSTR(kIOHIDTransportKey), CFSTR(kIOHIDTransportUSBValue));
    match = IOServiceMatching(kIOHIDDeviceKey);
    CFDictionarySetValue(match, CFSTR(kIOPropertyMatchKey), props);
    CFRelease(props);
    if (IOServiceGetMatchingServices(0, match, &iterator)) return NULL;

    pthread_mutex_lock(&gip_rumble_cs);

    while ((service = IOIteratorNext(iterator)))
    {
        used = FALSE;
        LIST_FOR_EACH_ENTRY(other, &gip_rumble_list, struct gip_rumble, entry)
            if ((used = IOObjectIsEqualTo(other->service, service))) break;
        if (used || count++) IOObjectRelease(service);
        else found = service;
    }
    IOObjectRelease(iterator);

    /* the driver has other reports for Xbox 360 controllers */
    if (count == 1 && get_ioregistry_number_value(found, CFSTR(kIOHIDMaxOutputReportSizeKey), &size) &&
        size == GIP_REPORT_SIZE && (rumble = calloc(1, sizeof(*rumble))))
    {
        attr = dispatch_queue_attr_make_with_autorelease_frequency(DISPATCH_QUEUE_SERIAL,
                                                                   DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
        rumble->service = found;
        rumble->queue = dispatch_queue_create("winebus.gip_rumble", attr);
        rumble->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, rumble->queue);
        dispatch_set_context(rumble->timer, rumble);
        dispatch_source_set_event_handler_f(rumble->timer, gip_rumble_timeout);
        dispatch_source_set_timer(rumble->timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_resume(rumble->timer);
        pthread_mutex_init(&rumble->cs, NULL);
        list_add_tail(&gip_rumble_list, &rumble->entry);
    }
    else if (found) IOObjectRelease(found);

    pthread_mutex_unlock(&gip_rumble_cs);

    TRACE("%u USB Xbox controllers, rumble %p\n", count, rumble);
    return rumble;
}

/* doesn't wait for the controller; of the calls made while it is busy with a command, only the last one is sent */
void gip_rumble_set(struct gip_rumble *rumble, UINT duration_ms, USHORT rumble_intensity, USHORT buzz_intensity,
                    USHORT left_intensity, USHORT right_intensity)
{
    IOReturn status;
    BOOL queued;

    pthread_mutex_lock(&rumble->cs);
    rumble->levels[0] = left_intensity / 655;
    rumble->levels[1] = right_intensity / 655;
    rumble->levels[2] = rumble_intensity / 655;
    rumble->levels[3] = buzz_intensity / 655;
    if (!rumble_intensity && !buzz_intensity && !left_intensity && !right_intensity) rumble->duration = 0;
    else if (!duration_ms || duration_ms > 2550) rumble->duration = 0xff;
    else rumble->duration = (duration_ms + 9) / 10;
    status = rumble->status;
    queued = rumble->queued;
    rumble->queued = TRUE;
    pthread_mutex_unlock(&rumble->cs);

    if (status) WARN("rumble %p, the last report failed, error %#x\n", rumble, status);
    if (!queued) dispatch_async_f(rumble->queue, rumble, gip_rumble_send);
}

/* waits for the queue, as winebus.so may be unloaded next */
void gip_rumble_destroy(struct gip_rumble *rumble)
{
    gip_rumble_set(rumble, 0, 0, 0, 0, 0);
    dispatch_sync_f(rumble->queue, rumble, gip_rumble_close);
    dispatch_release(rumble->timer);
    dispatch_release(rumble->queue);

    pthread_mutex_lock(&gip_rumble_cs);
    list_remove(&rumble->entry);
    pthread_mutex_unlock(&gip_rumble_cs);

    IOObjectRelease(rumble->service);
    pthread_mutex_destroy(&rumble->cs);
    free(rumble);
}

#else

NTSTATUS iohid_bus_init(void *args)
{
    WARN("IOHID support not compiled in!\n");
    return STATUS_NOT_IMPLEMENTED;
}

NTSTATUS iohid_bus_wait(void *args)
{
    WARN("IOHID support not compiled in!\n");
    return STATUS_NOT_IMPLEMENTED;
}

NTSTATUS iohid_bus_stop(void *args)
{
    WARN("IOHID support not compiled in!\n");
    return STATUS_NOT_IMPLEMENTED;
}

struct gip_rumble *gip_rumble_create(void)
{
    return NULL;
}

void gip_rumble_set(struct gip_rumble *rumble, UINT duration_ms, USHORT rumble_intensity, USHORT buzz_intensity,
                    USHORT left_intensity, USHORT right_intensity)
{
}

void gip_rumble_destroy(struct gip_rumble *rumble)
{
}

#endif /* __APPLE__ */
