use ente_core::crypto::Nonce;
use ente_image::image_compression::{EncodedImageFormat, encode_rgb};
use reqwest::Method;

use super::{
    people::{api, set_consent},
    *,
};

#[test]
fn syncs_immich_previews_and_encrypted_people_against_museum() -> TestResult {
    Museum::run_async(|origin| async move {
        let email = format!("immich-{}@example.org", Uuid::new_v4());
        let owner = create_account(&origin, &email).await;
        let home = TestHome::new();
        login(&home, "photos", &email, &["--host", &origin]);
        let (visible, key) = create_album(&origin, &owner, "Visible", "album").await;
        let (hidden, hidden_key) = create_album(&origin, &owner, "Hidden", "album").await;
        set_album_metadata(
            &origin,
            &owner,
            hidden,
            &hidden_key,
            "magic-metadata",
            json!({"visibility":2}),
        )
        .await;
        let png = encode_rgb(&[121; 24 * 36 * 3], 24, 36, EncodedImageFormat::Png)?;
        let metadata =
            json!({"title":"picture.png","fileType":0,"creationTime":1_700_000_000_000_000i64});
        // Like Ente on a phone, include what others share with this account.
        let friend =
            create_account(&origin, &format!("friend-{}@example.org", Uuid::new_v4())).await;
        let (incoming, incoming_key) = create_album(&origin, &friend, "Incoming", "album").await;
        share_album(&origin, &friend, &owner, &email, incoming, &incoming_key).await?;
        let (shared, _) = upload_fixture(
            &origin,
            &friend,
            incoming,
            &incoming_key,
            &png,
            metadata.clone(),
        )
        .await;
        let (photo, _) =
            upload_fixture(&origin, &owner, visible, &key, &png, metadata.clone()).await;
        let (private, _) =
            upload_fixture(&origin, &owner, hidden, &hidden_key, &png, metadata.clone()).await;
        upload_fixture(&origin, &owner, visible, &key, b"bad image", metadata).await;
        let directory = TempDir::new()?;
        let root = directory.path().join("previews");
        let api_key = directory.path().join("key");
        fs::write(&api_key, "fixture-secret")?;
        let mut server = mockito::Server::new_async().await;
        let url = server.url();
        let args = [
            "photos",
            "immich",
            "--library",
            root.to_str().unwrap(),
            "--api-key-file",
            api_key.to_str().unwrap(),
            "--url",
            &url,
        ];
        assert!(failure(&home.run(&args)).contains("enable machine learning"));
        assert!(!root.exists());
        set_consent(&origin, &owner, true).await;
        let lib = Uuid::new_v4();
        let asset = Uuid::new_v4();
        let shared_asset = Uuid::new_v4();
        let source = Uuid::new_v4();
        let _libraries = server
            .mock("GET", "/api/libraries")
            .match_header("x-api-key", "fixture-secret")
            .match_header("x-auth-token", mockito::Matcher::Missing)
            .with_body(json!([{"id":lib,"importPaths":["/library"]}]).to_string())
            .create_async()
            .await;
        let scans = server
            .mock("POST", format!("/api/libraries/{lib}/scan").as_str())
            .with_status(204)
            .expect(4)
            .create_async()
            .await;
        let queues = |n: u32| {
            ["library", "faceDetection", "metadataExtraction","thumbnailGeneration","facialRecognition"]
            .map(|name| json!({"name":name, "isPaused":false, "statistics":{
               "active": if name == "faceDetection" {n} else {0}, "delayed":0, "paused":0,"waiting":0,"failed":0
            }}))
        };
        let processing = server
            .mock("GET", "/api/queues")
            .with_body(json!(queues(3)).to_string())
            .create_async()
            .await;
        let pending = server
            .mock("POST", "/api/search/metadata")
            .with_body(json!({"assets":{"items":[]}}).to_string())
            .create_async()
            .await;
        let publish_only = home.json(&[args.as_slice(), &["--batch-size", "0"]].concat());
        assert_eq!(publish_only["previews"], 0);
        assert_eq!(publish_only["remaining"], 3);
        // Equal capture times use the larger ID first. The corrupt file is
        // skipped permanently without blocking the next item in the queue.
        let small = home.json(&[args.as_slice(), &["--batch-size", "1"]].concat());
        assert_eq!(small["previews"], 0);
        assert_eq!(small["skipped"], 1);
        assert_eq!(small["remaining"], 2);
        let first = home.json(&args);
        assert_eq!(first["previews"], 2);
        assert_eq!(first["pendingJobs"], 3);
        processing.remove_async().await;
        let _quiet = server
            .mock("GET", "/api/queues")
            .with_body(json!(queues(0)).to_string())
            .create_async()
            .await;
        assert_eq!(home.json(&args)["waitingForImmich"], 2);
        assert_eq!(first["skipped"], 1);
        assert!(first["people"].is_null());
        let marker: Value = serde_json::from_slice(&fs::read(root.join(".ente-people.json"))?)?;
        let namespace = marker["namespace"].as_str().unwrap();
        let path = root.join(namespace).join(format!("{photo}.jpg"));
        assert!(fs::read(&path)?.starts_with(b"\xff\xd8"));
        assert!(!root.join(namespace).join(format!("{private}.jpg")).exists());
        pending.remove_async().await;
        let found = |id: Uuid, file: i64, people: Value| {
            json!({"libraryId":lib,"id":id,"originalPath":format!("/library/{namespace}/{file}.jpg"),
                "isTrashed":false,"isOffline":false,"people":people})
        };
        let empty = found(shared_asset, shared, json!([]));
        let matched = json!({"assets":{"items":[
            found(asset, photo, json!([{"name":"Private name","id":source,"isHidden":false}])),
            empty,
        ]}});
        let page = server
            .mock("POST", "/api/search/metadata")
            .with_body(matched.to_string())
            .create_async()
            .await;
        let face = server
            .mock("GET", format!("/api/faces?id={asset}").as_str())
            .expect(1)
            .with_body(
                json!([{"person":{"id":source},"boundingBoxX1":1,"boundingBoxY1":2,
                "boundingBoxX2":14,"boundingBoxY2":18,"imageWidth":24,"imageHeight":36},
                {"person":null,"boundingBoxX1":15,"boundingBoxY1":2,
                "boundingBoxX2":20,"boundingBoxY2":9,"imageWidth":24,"imageHeight":36}])
                .to_string(),
            )
            .create_async()
            .await;
        let no_face = server
            .mock("GET", format!("/api/faces?id={shared_asset}").as_str())
            .expect(1)
            .with_body("[]")
            .create_async()
            .await;
        // Stands in for the private Immich database. It described one photo.
        let bin = directory.path().join("bin");
        fs::create_dir(&bin)?;
        let psql = bin.join("psql");
        let vector = json!(vec![1.0; 1152]);
        fs::write(
            &psql,
            format!("#!/bin/sh\n/bin/cat > \"$0.sql\"\necho '{asset}|{vector}'\n"),
        )?;
        fs::set_permissions(&psql, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
        let recognize = || -> Value {
            let mut command = home.command(&[args.as_slice(), &["--scenes", "--json"]].concat());
            let output = success(command.env("PATH", &bin).output().unwrap());
            serde_json::from_slice(&output.stdout).unwrap()
        };
        let second = recognize();
        let sql = fs::read_to_string(bin.join("psql.sql"))?;
        assert!(sql.contains(&asset.to_string()) && sql.contains(&shared_asset.to_string()));
        assert_eq!(second["added"], 0);
        assert_eq!(second["changes"]["created"], 1);
        assert_eq!(second["scenes"], 1);
        assert_eq!(second["photoRecords"], 2);
        let recovery = root.join(".people-backup");
        let auto_restore = [
            "photos",
            "enhanced-people",
            "restore",
            recovery.to_str().unwrap(),
        ];
        let first_copy = fs::read(&recovery)?;
        assert!(!String::from_utf8_lossy(&first_copy).contains("Private name"));
        assert_eq!(home.json(&auto_restore)["added"], 0);
        let wrapped: Value = api(Method::GET, &origin, &owner, "/user-entity/key?type=person")
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let people_key = Key::try_from_slice(&secretbox::decrypt(
            &b64::decode(wrapped["encryptedKey"].as_str().unwrap())?,
            &Nonce::try_from_slice(&b64::decode(wrapped["header"].as_str().unwrap())?)?,
            &Key::try_from_slice(&owner.secrets.master_key)?,
        )?)?;
        let diff = || async {
            api(
                Method::GET,
                &origin,
                &owner,
                "/user-entity/entity/diff?type=person&sinceTime=0&limit=100",
            )
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .json::<Value>()
            .await
            .unwrap()
        };
        let response = diff().await;
        assert!(!response.to_string().contains("Private name"));
        let open = |kind: &str| -> TestResult<Value> {
            for row in response["diff"].as_array().unwrap() {
                let data = blob::decrypt(
                    &b64::decode(row["encryptedData"].as_str().unwrap())?,
                    &Header::try_from_slice(&b64::decode(row["header"].as_str().unwrap())?)?,
                    &people_key,
                )?;
                let record: Value = serde_json::from_slice(&data)?;
                if record["kind"] == kind {
                    return Ok(record);
                }
            }
            Err(format!("no {kind} record").into())
        };
        assert_eq!(response["diff"].as_array().unwrap().len(), 3);
        assert_eq!(
            open("faces")?,
            json!({"namespace":"ente-plus.index","v":1,"kind":"faces","libraryId":namespace,
                "faces":[[photo, [62500, 5556, 83333, 25000], 0, 2, 0]],"noFaces":[shared]})
        );
        let code = ente_photos::scenes::encode(&[1.0; 1152]).unwrap();
        let code = b64::encode(&code.map(|value| value.to_le_bytes()[0]));
        assert_eq!(
            open("scenes")?,
            json!({"namespace":"ente-plus.index","v":1,"kind":"scenes","libraryId":namespace,
                "model":ente_photos::scenes::MODEL,"fileIDs":[photo],"vectors":code})
        );
        let record = open("person")?;
        assert_eq!(record["namespace"], "ente-plus.people");
        assert_eq!(record["libraryId"], namespace);
        assert_eq!(record["sourceId"], source.to_string());
        assert_eq!(record["kind"], "person");
        assert_eq!(record["name"], "Private name");
        assert_eq!(record["fileIDs"], json!([photo]));
        assert_eq!(record["avatarFileID"], photo);
        assert_eq!(
            record["faces"],
            json!([[photo, [4167, 5556, 58333, 50000], 0, 2, 0]])
        );
        assert!(b64::decode(record["avatar"].as_str().unwrap())?.starts_with(b"\xff\xd8"));
        let edited = blob::encrypt_json(
            &json!({"namespace":"ente-plus.people","v":1,"kind":"edit","sourceId":source,"name":"Edited"}),
            &people_key,
        )?;
        let edit: Value = api(Method::POST, &origin, &owner, "/user-entity/entity")
            .json(
                &json!({"type":"person","encryptedData":b64::encode(&edited.encrypted_data),
                "header":b64::encode(edited.decryption_header.as_bytes())}),
            )
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        // A genuine old Ente person record can share the same encryption key
        // and even the same source ID. It must not be claimed by the worker.
        let foreign =
            blob::encrypt_json(&json!({"name":"Original","sourceId":source}), &people_key)?;
        let old: Value = api(Method::POST, &origin, &owner, "/user-entity/entity")
            .json(
                &json!({"type":"person","encryptedData":b64::encode(&foreign.encrypted_data),
                "header":b64::encode(foreign.decryption_header.as_bytes())}),
            )
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let native_key = people::create_people_key(&origin, &owner).await;
        let native_id = people::save_person(
            &origin,
            &owner,
            &native_key,
            None,
            &json!({"name":"Native profile","isHidden":false}),
        )
        .await;
        let backup = directory.path().join("people.backup");
        let backup_path = backup.to_str().unwrap();
        let export = ["photos", "enhanced-people", "export", backup_path];
        let restore = ["photos", "enhanced-people", "restore", backup_path];
        assert_eq!(home.json(&export), json!({"profiles":1,"edits":1}));
        assert!(failure(&home.run(&export)).contains("new file"));
        let saved = fs::read(&backup)?;
        assert!(!String::from_utf8_lossy(&saved).contains("Edited"));
        assert_eq!(home.json(&restore)["added"], 0);
        fs::write(&backup, &saved[1..])?;
        assert!(!home.run(&restore).status.success());
        fs::write(&backup, &saved)?;
        let mut different_worker = args;
        let other = directory.path().join("elsewhere");
        different_worker[3] = other.to_str().unwrap();
        assert!(failure(&home.run(&different_worker)).contains("another worker owns this index"));
        assert_eq!(
            home.json(&args)["changes"],
            json!({"created":0,"updated":0,"removed":0})
        );
        let second_copy = fs::read(&recovery)?;
        assert_ne!(first_copy, second_copy);
        assert!(!String::from_utf8_lossy(&second_copy).contains("Edited"));
        assert_eq!(home.json(&auto_restore)["added"], 0);
        // A replay of the latest timestamp must leave an unchanged backup alone.
        assert_eq!(home.json(&args)["changes"]["created"], 0);
        assert_eq!(fs::read(&recovery)?, second_copy);
        let checkpoint = root.join(".people-cache");
        let bytes = fs::read(&checkpoint)?;
        assert!(!String::from_utf8_lossy(&bytes).contains("Private name"));
        fs::write(&checkpoint, b"corrupt checkpoint")?;
        assert_eq!(home.json(&args)["changes"]["created"], 0);
        assert!(fs::metadata(checkpoint)?.len() > 20);
        // A published photo is not read again.
        assert_eq!(recognize()["photoRecords"], 0);
        assert!(!fs::read_to_string(bin.join("psql.sql"))?.contains(&asset.to_string()));
        face.assert_async().await;
        no_face.assert_async().await;
        page.remove_async().await;
        let _missing = server
            .mock("POST", "/api/search/metadata")
            .with_body(json!({"assets":{"items":[empty]}}).to_string())
            .create_async()
            .await;
        assert_eq!(home.json(&args)["waitingForImmich"], 1);
        let kept = diff().await;
        assert!(
            kept["diff"]
                .as_array()
                .unwrap()
                .iter()
                .all(|row| row["isDeleted"] == false)
        );
        set_album_metadata(
            &origin,
            &owner,
            visible,
            &key,
            "magic-metadata",
            json!({"visibility":2}),
        )
        .await;
        let final_report = home.json(&args);
        assert_eq!(final_report["removed"], 1);
        assert_eq!(final_report["changes"]["removed"], 1);
        assert!(!path.exists());
        scans.assert_async().await;
        let result = diff().await;
        let live: Vec<_> = result["diff"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|row| row["isDeleted"] == false)
            .collect();
        // Without a recognizer the scenes stay as they were published, and
        // the shared photo is still known to have no faces.
        assert_eq!(live.len(), 4);
        assert_eq!(live[1]["id"], edit["id"]);
        assert_eq!(live[1]["encryptedData"], edit["encryptedData"]);
        assert_eq!(live[2]["id"], old["id"]);
        assert_eq!(live[2]["encryptedData"], old["encryptedData"]);
        assert!(failure(&home.run(&restore)).contains("refusing to overwrite"));
        // Simulate recovery after losing only Plus data on this disposable account.
        api(Method::DELETE, &origin, &owner, "/user-entity/entity")
            .query(&[("id", edit["id"].as_str().unwrap())])
            .send()
            .await?
            .error_for_status()?;
        fs::write(&backup, second_copy)?;
        assert_eq!(home.json(&restore)["added"], 2);
        fs::write(&backup, saved)?;
        assert_eq!(home.json(&restore)["added"], 0);
        let native: Value = api(
            Method::GET,
            &origin,
            &owner,
            "/user-entity/entity/diff?type=cgroup&sinceTime=0&limit=100",
        )
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
        assert_eq!(native["diff"].as_array().unwrap().len(), 1);
        assert_eq!(native["diff"][0]["id"], native_id);
        assert_eq!(native["diff"][0]["isDeleted"], false);
        Ok(())
    })
}
