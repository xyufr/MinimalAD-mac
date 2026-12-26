//! Pictures: 32-bit BGRA pixels in sRGB, either in memory or in a screen buffer that is used without a copy.
use objc2::{rc::Retained, AnyThread};
use objc2_app_kit::{
    NSBitmapImageFileType, NSBitmapImageRep, NSImageCompressionFactor, NSPasteboard, NSPasteboardTypePNG,
};
use objc2_core_foundation::CFRetained;
use objc2_core_graphics::{
    kCGColorSpaceSRGB, CGBitmapInfo, CGColorRenderingIntent, CGColorSpace, CGDataProvider, CGImage, CGImageAlphaInfo,
    CGImageByteOrderInfo,
};
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow, CVPixelBufferGetHeight,
    CVPixelBufferGetWidth, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress,
};
use objc2_foundation::{NSData, NSDictionary, NSNumber};
use std::{ffi::c_void, ptr::NonNull, sync::Arc};

enum Memory {
    Own(Vec<u32>),
    /// Locked for reading for as long as this exists.
    Buffer(CFRetained<CVPixelBuffer>, NonNull<u32>),
}

// SAFETY: the pixels are never written after creation, and CoreFoundation objects may be released on any thread.
unsafe impl Send for Memory {}
// SAFETY: as above.
unsafe impl Sync for Memory {}

impl Drop for Memory {
    fn drop(&mut self) {
        if let Self::Buffer(buffer, _) = self {
            // SAFETY: it was locked with the same flags when this was made.
            unsafe { CVPixelBufferUnlockBaseAddress(buffer, CVPixelBufferLockFlags::ReadOnly) };
        }
    }
}

/// Cheap to clone; clones share the pixels.
#[derive(Clone)]
pub struct Picture {
    pub width: usize,
    pub height: usize,
    /// Pixels from one row to the next.
    pub stride: usize,
    memory: Arc<Memory>,
}

impl Picture {
    pub fn new(width: usize, height: usize, pixels: Vec<u32>) -> Self {
        assert_eq!(pixels.len(), width * height);
        Self { width, height, stride: width, memory: Arc::new(Memory::Own(pixels)) }
    }

    /// `buffer` must hold 32-bit BGRA pixels.
    pub fn from_buffer(buffer: CFRetained<CVPixelBuffer>) -> Option<Self> {
        // SAFETY: the buffer is unlocked when `Memory` is dropped.
        if unsafe { CVPixelBufferLockBaseAddress(&buffer, CVPixelBufferLockFlags::ReadOnly) } != 0 {
            return None;
        }
        let (width, height) = (CVPixelBufferGetWidth(&buffer), CVPixelBufferGetHeight(&buffer));
        let stride = CVPixelBufferGetBytesPerRow(&buffer) / 4;
        let base = NonNull::new(CVPixelBufferGetBaseAddress(&buffer).cast())?;
        Some(Self { width, height, stride, memory: Arc::new(Memory::Buffer(buffer, base)) })
    }

    pub fn pixels(&self) -> &[u32] {
        match &*self.memory {
            Memory::Own(p) => p,
            // SAFETY: a locked BGRA buffer has `height` rows of `stride` pixels, aligned to at least 4 bytes.
            Memory::Buffer(_, base) => unsafe { std::slice::from_raw_parts(base.as_ptr(), self.stride * self.height) },
        }
    }

    pub fn row(&self, y: usize) -> &[u32] {
        &self.pixels()[y * self.stride..y * self.stride + self.width]
    }

    /// `RRGGBB`; coordinates outside are moved to the edge.
    pub fn color(&self, x: usize, y: usize) -> u32 {
        self.row(y.min(self.height - 1))[x.min(self.width - 1)] & 0xFF_FFFF
    }

    /// An image that shares the pixels.
    pub fn image(&self) -> CFRetained<CGImage> {
        unsafe extern "C-unwind" fn release(info: *mut c_void, _: NonNull<c_void>, _: usize) {
            // SAFETY: `info` is the pointer made by `Arc::into_raw` below, released once.
            drop(unsafe { Arc::from_raw(info.cast::<Memory>()) });
        }
        let pixels = self.pixels();
        let info = Arc::into_raw(self.memory.clone()).cast_mut().cast();
        let format = CGBitmapInfo(CGImageAlphaInfo::PremultipliedFirst.0 | CGImageByteOrderInfo::Order32Little.0);
        // SAFETY: the provider keeps the memory alive through `info`, and the sizes describe it exactly.
        unsafe {
            let provider = CGDataProvider::with_data(info, pixels.as_ptr().cast(), size_of_val(pixels), Some(release));
            CGImage::new(
                self.width,
                self.height,
                8,
                32,
                self.stride * 4,
                CGColorSpace::with_name(Some(kCGColorSpaceSRGB)).as_deref(),
                format,
                provider.as_deref(),
                std::ptr::null(),
                true,
                CGColorRenderingIntent::RenderingIntentDefault,
            )
            .expect("a supported pixel format")
        }
    }

    pub fn jpeg(&self) -> Option<Vec<u8>> {
        let rep = NSBitmapImageRep::initWithCGImage(NSBitmapImageRep::alloc(), &self.image());
        let quality: Retained<NSNumber> = NSNumber::new_f64(0.95);
        // SAFETY: the key is exported by AppKit and takes a number.
        let data = unsafe {
            let options = NSDictionary::from_slices(&[NSImageCompressionFactor], &[&*quality]);
            rep.representationUsingType_properties(NSBitmapImageFileType::JPEG, options.cast_unchecked())
        };
        data.map(|d| d.to_vec())
    }
}

/// Puts an encoded PNG on the clipboard. macOS offers it to other apps as TIFF too.
pub fn copy_png(png: &[u8]) -> bool {
    copy_png_to(&NSPasteboard::generalPasteboard(), png)
}

fn copy_png_to(board: &NSPasteboard, png: &[u8]) -> bool {
    board.clearContents();
    // SAFETY: a constant exported by AppKit.
    board.setData_forType(Some(&NSData::with_bytes(png)), unsafe { NSPasteboardTypePNG })
}

#[cfg(test)]
mod tests {
    use super::*;
    use objc2_app_kit::NSPasteboardTypeTIFF;

    #[test]
    fn images_share_pixels() {
        let p = Picture::new(2, 2, vec![0xFF11_2233, 0xFF44_5566, 0xFF77_8899, 0xFFAA_BBCC]);
        assert_eq!((p.color(1, 0), p.color(9, 9)), (0x44_5566, 0xAA_BBCC));
        let image = p.image();
        assert_eq!(Arc::strong_count(&p.memory), 2);
        assert_eq!(CGImage::width(Some(&image)), 2);
        drop(image);
        assert_eq!(Arc::strong_count(&p.memory), 1);
        assert!(p.jpeg().unwrap().starts_with(&[0xFF, 0xD8]));
    }

    #[test]
    fn clipboard_offers_tiff_for_png() {
        // A private pasteboard, so the user's clipboard stays as it is.
        let board = NSPasteboard::pasteboardWithUniqueName();
        let rep = NSBitmapImageRep::initWithCGImage(
            NSBitmapImageRep::alloc(),
            &Picture::new(1, 1, vec![0xFF11_2233]).image(),
        );
        // SAFETY: an empty dictionary is valid for every file type.
        let png = unsafe { rep.representationUsingType_properties(NSBitmapImageFileType::PNG, &NSDictionary::new()) };
        assert!(copy_png_to(&board, &png.unwrap().to_vec()));
        // SAFETY: a constant exported by AppKit.
        let tiff = board.dataForType(unsafe { NSPasteboardTypeTIFF });
        // SAFETY: a method without arguments that frees this private pasteboard.
        let _: () = unsafe { objc2::msg_send![&board, releaseGlobally] };
        assert!(tiff.is_some());
    }
}
