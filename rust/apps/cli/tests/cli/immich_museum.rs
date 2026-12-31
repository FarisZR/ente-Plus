use std::io::Read;

use ente_core::crypto::Nonce;
use ente_image::image_compression::{EncodedImageFormat, encode_rgb};
use flate2::{Compression, read::GzDecoder, write::GzEncoder};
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
        assert_eq!(publish_only["remaining"], 2);
        // Equal capture times use the larger ID first. The corrupt file is
        // skipped permanently without blocking the next item in the queue.
        let small = home.json(&[args.as_slice(), &["--batch-size", "1"]].concat());
        assert_eq!(small["previews"], 0);
        assert_eq!(small["skipped"], 1);
        assert_eq!(small["remaining"], 1);
        let first = home.json(&args);
        assert_eq!(first["previews"], 1);
        assert_eq!(first["pendingJobs"], 3);
        processing.remove_async().await;
        let _quiet = server
            .mock("GET", "/api/queues")
            .with_body(json!(queues(0)).to_string())
            .create_async()
            .await;
        assert_eq!(home.json(&args)["waitingForImmich"], 1);
        assert_eq!(first["skipped"], 1);
        assert!(first["people"].is_null());
        let marker: Value = serde_json::from_slice(&fs::read(root.join(".ente-people.json"))?)?;
        let namespace = marker["namespace"].as_str().unwrap();
        let path = root.join(namespace).join(format!("{photo}.jpg"));
        assert!(fs::read(&path)?.starts_with(b"\xff\xd8"));
        assert!(!root.join(namespace).join(format!("{private}.jpg")).exists());
        pending.remove_async().await;
        let matched = json!({"assets":{"items":[{
            "libraryId":lib, "id":asset,"originalPath":format!("/library/{namespace}/{photo}.jpg"),
            "isTrashed":false,"isOffline":false,"people":[{"name":"Private name","id":source,"isHidden":false}]
        }]}});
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
                "boundingBoxX2":14,"boundingBoxY2":18,"imageWidth":24,"imageHeight":36}])
                .to_string(),
            )
            .create_async()
            .await;
        let second = home.json(&args);
        assert_eq!(second["added"], 0);
        assert_eq!(second["changes"]["created"], 1);
        let wrapped: Value = api(Method::GET, &origin, &owner, "/user-entity/key?type=immich")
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
                "/user-entity/entity/diff?type=immich&sinceTime=0&limit=100",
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
        let row = &response["diff"][0];
        let compressed = blob::decrypt(
            &b64::decode(row["encryptedData"].as_str().unwrap())?,
            &Header::try_from_slice(&b64::decode(row["header"].as_str().unwrap())?)?,
            &people_key,
        )?;
        let mut data = String::new();
        GzDecoder::new(&compressed[..]).read_to_string(&mut data)?;
        let record: Value = serde_json::from_str(&data)?;
        assert_eq!(record["sourceId"], source.to_string());
        assert_eq!(record["kind"], "person");
        assert_eq!(record["name"], "Private name");
        assert_eq!(record["fileIDs"], json!([photo]));
        assert_eq!(record["avatarFileID"], photo);
        assert!(b64::decode(record["avatar"].as_str().unwrap())?.starts_with(b"\xff\xd8"));
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(
            json!({"v":1,"kind":"edit","sourceId":source,"name":"Edited"})
                .to_string()
                .as_bytes(),
        )?;
        let edited = blob::encrypt(&encoder.finish()?, &people_key)?;
        let edit: Value = api(Method::POST, &origin, &owner, "/user-entity/entity")
            .json(
                &json!({"type":"immich","encryptedData":b64::encode(&edited.encrypted_data),
                "header":b64::encode(edited.decryption_header.as_bytes())}),
            )
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        assert_eq!(
            home.json(&args)["changes"],
            json!({"created":0,"updated":0,"removed":0})
        );
        let checkpoint = root.join(".people-cache");
        let bytes = fs::read(&checkpoint)?;
        assert!(!String::from_utf8_lossy(&bytes).contains("Private name"));
        fs::write(&checkpoint, b"corrupt checkpoint")?;
        assert_eq!(home.json(&args)["changes"]["created"], 0);
        assert!(fs::metadata(checkpoint)?.len() > 20);
        face.assert_async().await;
        page.remove_async().await;
        let _missing = server
            .mock("POST", "/api/search/metadata")
            .with_body(json!({"assets":{"items":[]}}).to_string())
            .create_async()
            .await;
        assert_eq!(home.json(&args)["waitingForImmich"], 1);
        assert_eq!(diff().await["diff"][0]["isDeleted"], false);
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
        assert_eq!(live.len(), 1);
        assert_eq!(live[0]["id"], edit["id"]);
        assert_eq!(live[0]["encryptedData"], edit["encryptedData"]);
        Ok(())
    })
}
