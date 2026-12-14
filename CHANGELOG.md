# Changelog

## 1.0.2

- Aligned device model, language, and operating system version fields with Unity SDK 4.0.4 on iOS.
- Aligned event local time with Unity's offset precedence and unknown values.
- Aligned variant and segment helpers with Unity, including storing `null` after removing the last value.

## 1.0.1

- Changed `retention_day` to count UTC calendar-day boundaries since first open, instead of complete elapsed 24-hour periods.
- For example, first open at 23:30 UTC and an event at 00:00 UTC the next day now gives `retention_day = 1`, even though only 30 minutes have elapsed.
