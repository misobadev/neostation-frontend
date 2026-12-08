-- The database a fresh install of release v1.0.0-rc.2+3002 (tag
-- `v1.0.0-rc.2+3002`, commit a91f2f0b) creates: database version 191. Loaded
-- by test/support/release_database.dart; test/release_upgrade_test.dart
-- upgrades it to the current code's version.
--
-- Made by the release's own start-up path, not by hand: in a worktree of the
-- tag (`git worktree add --detach <dir> 'v1.0.0-rc.2+3002'`, then
-- `flutter pub get`), this temporary test was added as
-- test/zz_write_release_db_test.dart:
--
--   import 'package:flutter_test/flutter_test.dart';
--   import 'package:shared_preferences/shared_preferences.dart';
--   import 'package:neostation/data/datasources/sqlite_service.dart';
--
--   void main() {
--     TestWidgetsFlutterBinding.ensureInitialized();
--     test('write the freshly installed database', () async {
--       const dir = String.fromEnvironment('RELEASE_DB_DIR');
--       SharedPreferences.setMockInitialValues({'custom_user_data_path': dir});
--       await SqliteService.initDatabase();
--       await SqliteService.closeDatabase();
--     });
--   }
--
-- and run with an empty folder whose parent is empty too (the desktop start-up
-- looks for an older database beside it):
--
--   flutter test --dart-define=RELEASE_DB_DIR=<tmp>/user-data \
--     test/zz_write_release_db_test.dart
--
-- `SqliteService.initDatabase()` opens <tmp>/user-data/data.sqlite as the app
-- does: `_onConfigure` (which already creates user_rom_folders,
-- user_custom_save_folders, user_screenscraper_config and app_neo_sync_state
-- in its own spelling, before `_onCreate`), then `_onCreate` with its seed
-- data from assets/data/, then the `user_version` stamp. Nothing of that
-- path was skipped. The file was then dumped with the sqlite3 shell (3.50):
--
--   cp data.sqlite copy.sqlite
--   sqlite3 copy.sqlite 'DELETE FROM app_ra_game_list;'
--   sqlite3 copy.sqlite .dump
--
-- and `PRAGMA user_version = 191;` appended (.dump leaves it out).
--
-- Left out: the 18,079 rows of app_ra_game_list (the RetroAchievements
-- catalogue seeded from assets/data/ra_insert.sql: they took the full dump
-- to 3.4 MB, 0.9 MB gzipped, against 18 KB without them). No migration
-- after v191 reads or changes that table, and the app re-seeds it at launch
-- whenever the bundled catalogue changes. Its schema is kept. Also not
-- here, because they run after the database opens rather than in creating
-- it: the systems and emulators synced from assets/systems/, and the
-- user_config row, created the first time a setting is saved.
PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;
CREATE TABLE user_rom_folders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        path TEXT NOT NULL UNIQUE
      );
CREATE TABLE user_custom_save_folders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        system_folder_name TEXT NOT NULL COLLATE NOCASE,
        emulator_slug TEXT NOT NULL,
        folder_path TEXT NOT NULL,
        UNIQUE(system_folder_name, emulator_slug)
      );
CREATE TABLE user_screenscraper_config (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          scrape_mode TEXT NOT NULL DEFAULT 'new_only',
          max_requests_per_minute INTEGER DEFAULT 10,
          timeout_seconds INTEGER DEFAULT 30,
          scrape_metadata INTEGER DEFAULT 1,
          scrape_images INTEGER DEFAULT 1,
          scrape_videos INTEGER DEFAULT 1,
          updated_at TEXT DEFAULT CURRENT_TIMESTAMP
        , region_priority TEXT DEFAULT '["wor","us","eu","jp","sp","fr","de","it","kr","cn"]', scrape_media_types TEXT DEFAULT '["fanart","ss","wheel","box2D","video"]');
INSERT INTO user_screenscraper_config VALUES(1,'new_only',10,30,1,1,1,'2026-12-05 13:13:24','["wor","us","eu","jp","sp","fr","de","it","kr","cn"]','["fanart","ss","wheel","box2D","video"]');
CREATE TABLE app_neo_sync_state (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      provider TEXT NOT NULL DEFAULT 'neosync',
      file_path TEXT NOT NULL,
      local_modified_at INTEGER NOT NULL,
      cloud_updated_at INTEGER NOT NULL,
      file_size INTEGER NOT NULL,
      file_hash TEXT,
      UNIQUE(provider, file_path)
    );
CREATE TABLE app_os (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL UNIQUE
      );
INSERT INTO app_os VALUES(1,'windows');
INSERT INTO app_os VALUES(2,'android');
INSERT INTO app_os VALUES(3,'linux');
INSERT INTO app_os VALUES(4,'macos');
INSERT INTO app_os VALUES(5,'ios');
CREATE TABLE app_systems (
          id TEXT PRIMARY KEY,
          screenscraper_id INTEGER,
          ra_id INTEGER,
          ra_hash_algo TEXT,
          ra_hash_mode TEXT,
          real_name TEXT NOT NULL,
          short_name TEXT,
          folder_name TEXT NOT NULL UNIQUE,
          launch_date DATE,
          description TEXT,
          manufacturer TEXT,
          type TEXT,
          color1 TEXT,
          color2 TEXT,
          multidisc INTEGER NOT NULL DEFAULT 0,
          neosync_json TEXT
      );
INSERT INTO app_systems VALUES('all',0,0,NULL,NULL,'All Systems',NULL,'all','2024-01-01','Collection of all systems available in NeoStation.',NULL,NULL,NULL,NULL,0,NULL);
CREATE TABLE app_system_folders (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          system_id TEXT NOT NULL,
          folder_name TEXT NOT NULL,
          FOREIGN KEY (system_id) REFERENCES app_systems(id) ON DELETE CASCADE,
          UNIQUE(system_id, folder_name)
      );
CREATE TABLE app_system_extensions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          system_id TEXT NOT NULL,
          extension TEXT NOT NULL,
          FOREIGN KEY (system_id) REFERENCES app_systems(id) ON DELETE CASCADE,
          UNIQUE(system_id, extension)
      );
CREATE TABLE app_emulators (
          unique_identifier TEXT NOT NULL,
          os_id INTEGER NOT NULL,
          system_id TEXT NOT NULL,
          name TEXT NOT NULL,
          is_standalone INTEGER NOT NULL DEFAULT 0,
          core_filename TEXT,
          is_default INTEGER NOT NULL DEFAULT 0,
          is_default_core INTEGER NOT NULL DEFAULT 0,
          is_default_standalone INTEGER NOT NULL DEFAULT 0,
          is_ra_compatible INTEGER NOT NULL DEFAULT 0,
          android_package_name TEXT,
          android_activity_name TEXT,
          neosync_slug TEXT,
          supported_extensions TEXT,
          PRIMARY KEY (os_id, unique_identifier),
          FOREIGN KEY (os_id) REFERENCES app_os(id) ON DELETE CASCADE,
          FOREIGN KEY (system_id) REFERENCES app_systems(id) ON DELETE CASCADE
      );
CREATE TABLE user_config (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        last_scan TEXT,
        game_view_mode TEXT DEFAULT 'list',
        system_view_mode TEXT DEFAULT 'grid',
        theme_name TEXT DEFAULT 'system',
        video_sound INTEGER DEFAULT 1,
        ra_user TEXT,
        show_game_info INTEGER DEFAULT 0,
        is_fullscreen INTEGER DEFAULT 1,
        bartop_exit_poweroff INTEGER DEFAULT 0,
        scan_on_startup INTEGER DEFAULT 1,
        ignore_hidden_files INTEGER DEFAULT 1,
        setup_completed INTEGER DEFAULT 0,
        hide_bottom_screen INTEGER DEFAULT 0,
        sfx_enabled INTEGER DEFAULT 1,
        sfx_volume REAL DEFAULT 0.75,
        custom_sfx TEXT,
        system_sort_by TEXT DEFAULT 'alphabetical',
        ignore_articles_in_game_sort INTEGER DEFAULT 0,
        video_previews INTEGER DEFAULT 1,
        video_preview_delay INTEGER DEFAULT 2,
        collection_sort_by TEXT DEFAULT 'name',
        collection_sort_order TEXT DEFAULT 'asc',
        system_sort_order TEXT DEFAULT 'asc',
        app_language TEXT DEFAULT 'en',
        active_theme TEXT DEFAULT '',
        hide_recent_card INTEGER DEFAULT 0,
        recent_card_size TEXT DEFAULT '2x1',
        -- Unused since the vertical action rail was removed. Kept so a fresh
        -- install matches the schema migration v103 left on upgraded devices.
        legend_hidden INTEGER DEFAULT 0,
        game_details_tab TEXT DEFAULT 'wheel',
        hide_tab_sync INTEGER DEFAULT 0,
        hide_tab_achievements INTEGER DEFAULT 0,
        hide_tab_scraper INTEGER DEFAULT 0,
        hide_tab_romm INTEGER DEFAULT 0,
        hide_tab_search INTEGER DEFAULT 0,
        hide_search_card INTEGER DEFAULT 1,
        android_apps_as_tab INTEGER DEFAULT 0,
        hide_tab_discovery INTEGER DEFAULT 0,
        active_sync_provider TEXT DEFAULT 'neosync',
        systems_version TEXT DEFAULT '',
        -- Generation stamp of the bundled RA seed asset that is currently
        -- loaded into app_ra_game_list. Read from the file's own header, so it
        -- moves whenever the asset is regenerated. See migration v138.
        ra_seed_stamp TEXT DEFAULT '',
        neostation_app_version TEXT DEFAULT '',
        auto_update_app INTEGER DEFAULT 1,
        auto_update_systems INTEGER DEFAULT 1,
        system_grid_columns TEXT DEFAULT 'M',
        discovery_grid_columns TEXT DEFAULT 'M',
        discovery_view_mode TEXT DEFAULT 'grid',
        android_grid_columns TEXT DEFAULT 'M',
        game_grid_columns TEXT DEFAULT 'M',
        game_list_size TEXT DEFAULT 'S',
        game_carousel_card_style TEXT DEFAULT 'fanart',
        use_12_hour_clock INTEGER DEFAULT 0,
        dock_apps TEXT,
        dock_enabled INTEGER DEFAULT 1,
        secondary_hide_system_logo INTEGER DEFAULT 0,
        dock_slot_count INTEGER DEFAULT 3,
        now_playing_dim_delay INTEGER DEFAULT 3,
        now_playing_dim_level INTEGER DEFAULT 100,
        fanart_dim_level INTEGER DEFAULT 25,
        esde_folder_path TEXT DEFAULT '',
        show_achievements_badge INTEGER DEFAULT 0,
        show_cloud_sync_icon INTEGER DEFAULT 1,
        ra_match_on_startup INTEGER DEFAULT 0,
        subfolder_view_all INTEGER DEFAULT 0,
        hide_system_logos INTEGER DEFAULT 0,
        performance_mode INTEGER DEFAULT 0,
        neoglass_blur INTEGER DEFAULT 0,
        neoglass_transparency INTEGER DEFAULT 10,
        neoglass_border_width REAL DEFAULT 2,
        corner_radius INTEGER DEFAULT 3
      );
CREATE TABLE user_detected_systems (
        app_system_id TEXT NOT NULL,
        actual_folder_name TEXT,
        detected_at TEXT DEFAULT CURRENT_TIMESTAMP,
        is_hidden INTEGER DEFAULT 0,
        FOREIGN KEY (app_system_id) REFERENCES app_systems(id) ON DELETE CASCADE,
        UNIQUE(app_system_id)
      );
CREATE TABLE user_emulator_config (
        emulator_unique_id TEXT NOT NULL,
        emulator_path TEXT NOT NULL,
        is_user_default INTEGER DEFAULT NULL,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP,
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY(emulator_unique_id)
      );
CREATE TABLE user_roms (
        app_system_id TEXT NOT NULL,
        app_emulator_unique_id TEXT,
        app_emulator_os_id INTEGER,
        app_alternative_emulators_id INTEGER,
        virtual_folder_name TEXT, -- DEPRECATED: Column to be removed in next migration
        filename TEXT NOT NULL,
        rom_path TEXT NOT NULL COLLATE NOCASE,
        ra_hash TEXT,
        -- ScreenScraper dump identity: md5 (ss_hash), crc32 and size of the ROM
        -- image itself. Distinct from ra_hash, which is RetroAchievements' own
        -- per-console transform and matches nothing else. See migration v135.
        ss_hash TEXT,
        rom_crc32 TEXT,
        rom_size INTEGER,
        rom_fingerprint_skipped TEXT,
        -- ScreenScraper game the user picked by hand (Identify…); NULL means
        -- match automatically. See migration v165.
        ss_manual_game_id INTEGER,
        -- Android apps only: 1 = the user marked it a game, listed under
        -- "Android Games" instead of the Android tab. See migration v191.
        is_android_game INTEGER DEFAULT 0,
        id_ra INTEGER,
        ra_match_source TEXT,
        ra_hash_skipped TEXT,
        is_favorite INTEGER DEFAULT 0,
        is_hidden INTEGER DEFAULT 0,
        play_time INTEGER DEFAULT 0,
        last_played TEXT,
        cloud_sync_enabled INTEGER DEFAULT 1,
        title_id TEXT,
        title_name TEXT,
        description TEXT,
        year TEXT,
        developer TEXT,
        publisher TEXT,
        genre TEXT,
        players TEXT,
        box2d_aspect_ratio TEXT,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP,
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (app_system_id) REFERENCES app_systems(id) ON DELETE CASCADE,
        FOREIGN KEY (app_emulator_os_id, app_emulator_unique_id) REFERENCES app_emulators(os_id, unique_identifier),
        UNIQUE(rom_path)
      );
CREATE TABLE user_screenscraper_credentials (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        username TEXT,
        password TEXT,
        user_id TEXT,
        level TEXT,
        contribution TEXT,
        maxthreads TEXT,
        requests_today INTEGER DEFAULT 0,
        max_requests_per_day INTEGER DEFAULT 0,
        requests_ko_today INTEGER DEFAULT 0,
        max_requests_ko_per_day INTEGER DEFAULT 0,
        max_download_speed INTEGER DEFAULT 0,
        visites INTEGER DEFAULT 0,
        last_visit TEXT,
        fav_region TEXT,
        preferred_language TEXT DEFAULT 'en',
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP
      );
CREATE TABLE user_screenscraper_system_metadata (
        app_system_id TEXT NOT NULL,
        system_name TEXT,
        manufacturer TEXT,
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (app_system_id) REFERENCES app_systems(id) ON DELETE CASCADE,
        UNIQUE(app_system_id)
      );
CREATE TABLE user_romm_config (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      server_url TEXT,
      username TEXT,
      password TEXT,
      api_key TEXT,
      access_token TEXT,
      refresh_token TEXT,
      token_expires INTEGER,
      last_verified TEXT,
      updated_at TEXT DEFAULT CURRENT_TIMESTAMP
    );
CREATE TABLE user_screenscraper_metadata (
        app_system_id TEXT NOT NULL,
        filename TEXT NOT NULL,
        id_ra INTEGER,
        real_name TEXT,
        description_en TEXT,
        description_es TEXT,
        description_fr TEXT,
        description_de TEXT,
        description_it TEXT,
        description_pt TEXT,
        rating REAL,
        release_date TEXT,
        developer TEXT,
        publisher TEXT,
        genre TEXT,
        players TEXT,
        is_fully_scraped INTEGER DEFAULT 0,
        esde_media_subdir TEXT,
        esde_imported INTEGER DEFAULT 0,
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (app_system_id) REFERENCES app_systems(id) ON DELETE CASCADE,
        UNIQUE(app_system_id, filename)
      );
CREATE TABLE user_screenscraper_system_config (
          app_system_id TEXT PRIMARY KEY,
          enabled BOOLEAN NOT NULL DEFAULT 1,
          FOREIGN KEY (app_system_id) REFERENCES app_systems(id) ON DELETE CASCADE
      );
CREATE TABLE user_system_settings (
        app_system_id TEXT NOT NULL,
        recursive_scan INTEGER DEFAULT 1,
        hide_extension INTEGER DEFAULT 1,
        hide_parentheses INTEGER DEFAULT 1,
        hide_brackets INTEGER DEFAULT 1,
        custom_background_path TEXT,
        custom_logo_path TEXT,
        hide_logo INTEGER DEFAULT 0,
        prefer_file_name INTEGER DEFAULT 0,
        subfolder_view INTEGER DEFAULT 0,
        esde_media_dir TEXT,
        updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (app_system_id) REFERENCES app_systems(id) ON DELETE CASCADE,
        UNIQUE(app_system_id)
      );
CREATE TABLE app_romm_rom_map (
      romname TEXT NOT NULL,
      system_folder TEXT NOT NULL,
      romm_rom_id INTEGER NOT NULL,
      romm_fs_name TEXT,
      link_source TEXT,
      updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (romname, system_folder)
    );
CREATE TABLE app_romm_play_sessions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      romm_rom_id INTEGER NOT NULL,
      rom_path TEXT,
      start_time TEXT NOT NULL,
      end_time TEXT NOT NULL,
      duration_ms INTEGER NOT NULL,
      created_at TEXT DEFAULT CURRENT_TIMESTAMP,
      UNIQUE(romm_rom_id, start_time)
    );
CREATE TABLE app_romm_playtime_state (
      romm_rom_id INTEGER PRIMARY KEY,
      pushed_ms INTEGER NOT NULL DEFAULT 0,
      remote_applied_ms INTEGER NOT NULL DEFAULT 0,
      last_pulled_at TEXT,
      updated_at TEXT DEFAULT CURRENT_TIMESTAMP
    );
CREATE TABLE user_collections (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      collection_type TEXT NOT NULL DEFAULT 'manual',
      rules_json TEXT,
      image_path TEXT,
      color1 TEXT,
      color2 TEXT,
      sort_order INTEGER NOT NULL DEFAULT 0,
      created_at TEXT DEFAULT CURRENT_TIMESTAMP,
      updated_at TEXT DEFAULT CURRENT_TIMESTAMP
    );
CREATE TABLE user_collection_items (
      collection_id TEXT NOT NULL,
      rom_path TEXT NOT NULL COLLATE NOCASE,
      sort_order INTEGER NOT NULL DEFAULT 0,
      created_at TEXT DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY (collection_id, rom_path),
      FOREIGN KEY (collection_id) REFERENCES user_collections(id) ON DELETE CASCADE,
      FOREIGN KEY (rom_path) REFERENCES user_roms(rom_path) ON DELETE CASCADE
    );
CREATE TABLE user_discovery_picks (
        week_key TEXT NOT NULL,
        slot_id TEXT NOT NULL,
        section TEXT NOT NULL,
        genre_bucket TEXT,
        slot_order INTEGER NOT NULL DEFAULT 0,
        rom_path TEXT NOT NULL COLLATE NOCASE,
        reroll_count INTEGER NOT NULL DEFAULT 0,
        created_at TEXT DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (week_key, slot_id)
      );
CREATE TABLE app_ra_catalogue_sync (
      console_id INTEGER PRIMARY KEY,
      refreshed_at TEXT NOT NULL,
      match_pending INTEGER NOT NULL DEFAULT 1
    );
CREATE TABLE app_ra_game_list (
          id INTEGER,
          game_id INTEGER NOT NULL,
          title TEXT NOT NULL,
          console_id INTEGER NOT NULL,
          console_name TEXT NOT NULL,
          image_icon TEXT,
          num_achievements INTEGER NOT NULL DEFAULT 0,
          num_leaderboards INTEGER NOT NULL DEFAULT 0,
          points INTEGER NOT NULL DEFAULT 0,
          date_modified TEXT,
          forum_topic_id INTEGER,
          hash TEXT NOT NULL
      );
CREATE INDEX idx_neo_sync_state_provider_file_path
    ON app_neo_sync_state(provider, file_path);
CREATE INDEX idx_user_roms_app_system_id ON user_roms(app_system_id);
CREATE INDEX idx_user_roms_ra_hash ON user_roms(ra_hash);
CREATE INDEX idx_user_roms_ss_hash ON user_roms(ss_hash);
CREATE INDEX idx_user_roms_rom_crc32 ON user_roms(rom_crc32);
CREATE INDEX idx_user_roms_filename ON user_roms(filename);
CREATE INDEX idx_user_roms_is_favorite ON user_roms(is_favorite);
CREATE INDEX idx_user_roms_id_ra ON user_roms(id_ra);
CREATE INDEX idx_user_screenscraper_metadata_filename ON user_screenscraper_metadata(filename);
CREATE INDEX idx_user_screenscraper_metadata_app_system_id ON user_screenscraper_metadata(app_system_id);
CREATE INDEX idx_user_screenscraper_metadata_developer ON user_screenscraper_metadata(developer);
CREATE INDEX idx_user_screenscraper_metadata_publisher ON user_screenscraper_metadata(publisher);
CREATE INDEX idx_user_screenscraper_metadata_genre ON user_screenscraper_metadata(genre);
CREATE INDEX idx_user_screenscraper_metadata_release_date ON user_screenscraper_metadata(release_date);
CREATE INDEX idx_user_screenscraper_metadata_is_fully_scraped ON user_screenscraper_metadata(is_fully_scraped);
CREATE INDEX idx_app_ra_game_list_console_id ON app_ra_game_list(console_id);
CREATE INDEX idx_app_ra_game_list_game_id ON app_ra_game_list(game_id);
CREATE INDEX idx_app_ra_game_list_hash ON app_ra_game_list(hash);
CREATE INDEX idx_app_ra_game_list_title ON app_ra_game_list(title);
CREATE INDEX idx_app_systems_folder_name ON app_systems(folder_name);
CREATE INDEX idx_system_folders_name ON app_system_folders(folder_name);
CREATE INDEX idx_user_emulator_config_is_user_default ON user_emulator_config(is_user_default);
CREATE INDEX idx_romm_rom_map_id
    ON app_romm_rom_map(romm_rom_id);
CREATE INDEX idx_romm_play_sessions_rom_id
    ON app_romm_play_sessions(romm_rom_id);
CREATE INDEX idx_collection_items_rom
    ON user_collection_items(rom_path);
CREATE INDEX idx_user_discovery_picks_week ON user_discovery_picks(week_key);
COMMIT;
PRAGMA user_version = 191;
