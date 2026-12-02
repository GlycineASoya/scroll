# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Added CHANGELOG.md file
- [issue-16](https://github.com/GlycineASoya/scroll/issues/16) Added item logic from the widget and the main app
- [20](https://github.com/GlycineASoya/scroll/issues/20) Added syncing push-syncing mechanism
- [7](https://github.com/GlycineASoya/scroll/issues/7) Added lists CRUD: create, rename, trash/restore, unsubscribe from shared lists (app and widget)

### Changed

- [18](https://github.com/GlycineASoya/scroll/issues/18) Updated item displaying logic (first local, then synced)
- [7](https://github.com/GlycineASoya/scroll/issues/7) Sync covers all lists, not only the active one; sync state is tracked per list
- [7](https://github.com/GlycineASoya/scroll/issues/7) Drive files are addressed by file id, so lists with the same file name (e.g. a shared `Main_List`) no longer collide
- [7](https://github.com/GlycineASoya/scroll/issues/7) Drive push notifications watch every list file

### Fixed

- bugfix sync and push notification
- [7](https://github.com/GlycineASoya/scroll/issues/7) All lists were marked as trashed when Drive was unreachable
- [7](https://github.com/GlycineASoya/scroll/issues/7) Drive requests failed an hour after sign-in (expired access token)
- [7](https://github.com/GlycineASoya/scroll/issues/7) Items added from the widget could land in another list after switching
- [7](https://github.com/GlycineASoya/scroll/issues/7) Switching lists in the widget could break its list and buttons
- [7](https://github.com/GlycineASoya/scroll/issues/7) Local edits could be overwritten by concurrent widget/background changes
